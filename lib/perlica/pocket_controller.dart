import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'pocket_admission.dart';
import 'pocket_agenda.dart';
import 'pocket_bridge.dart';
import 'pocket_inbox_preferences.dart';
import 'pocket_mind.dart';
import 'pocket_persona.dart';
import 'pocket_photo.dart';
import 'pocket_quote.dart';
import 'pocket_reply_stickers.dart';
import 'pocket_stickers.dart';
import 'pocket_voice_clip.dart';

export 'pocket_admission.dart' show PocketAdmission;
export 'pocket_bridge.dart' show PerlicaPocketBridge, PocketBridgeException;
export 'pocket_mind.dart';

/// Exact, source-ID-free disclosure of saved text that a confirmed request
/// would add to provider messages. Instances are issued by one controller and
/// are deliberately identity-bound at send time.
class PocketSavedContextPreview {
  PocketSavedContextPreview._({
    required this.controllerToken,
    required this.confirmationEpoch,
    required this.nativeRevision,
    required this.archiveEpoch,
    required this.archiveVersion,
    required this.question,
    required List<Map<String, String>> rows,
  }) : rows = List<Map<String, String>>.unmodifiable(
         rows.map((row) => Map<String, String>.unmodifiable(row)),
       ),
       contextBytes = utf8.encode(jsonEncode(rows)).length;

  /// Opaque controller/revision binding; do not display or send these values.
  final String controllerToken;
  final String confirmationEpoch;
  final String nativeRevision;
  final int archiveEpoch;
  final int archiveVersion;
  final String question;
  final List<Map<String, String>> rows;
  /// UTF-8 size of the canonical JSON representation of [rows].
  final int contextBytes;
}

/// One-request disclosure of recent, completed ordinary text rows. Carries no
/// source turn IDs and has no authority after scope, epoch, question or rows
/// change. Unlike saved-context recall, this never writes the current turn.
class PocketRecentContextPreview {
  PocketRecentContextPreview._(this.nonce, this.owner, this.epoch,
      this.revision, this.question, List<Map<String, String>> rows, this.bytes)
      : rows = List<Map<String, String>>.unmodifiable(
          rows.map((row) => Map<String, String>.unmodifiable(row)));
  final int nonce, owner, epoch, bytes;
  final String revision, question;
  final List<Map<String, String>> rows;
}

/// Disclosure used to enable the optional, one-session sliding recent window.
/// It contains only labelled wire rows (no turn IDs and no draft/current text).
/// The disclosure is immutable and may only be granted by the controller which
/// issued it.
class PocketRecentSessionDisclosure {
  PocketRecentSessionDisclosure._(List<Map<String, String>> rows, this.bytes, this._owner,
      this._revision, this._epoch)
      : rows = List<Map<String, String>>.unmodifiable(
          rows.map((row) => Map<String, String>.unmodifiable(row)));

  final List<Map<String, String>> rows;
  final int bytes;
  final int _owner;
  final String _revision;
  final int _epoch;
  bool _discarded = false;
}

/// Opaque identity-bound grant for automatic recent context.  The same object
/// can slide to a newer epoch after a successful stored standard turn; callers
/// must never construct or copy one themselves.
class PocketRecentSessionGrant {
  PocketRecentSessionGrant._(this._owner, this._scope, this._revision,
      this._disclosure, this._epoch);

  final int _owner;
  final String _scope;
  final String _revision;
  PocketRecentSessionDisclosure _disclosure;
  int _epoch;

  void _moveToEpoch(int epoch, PocketRecentSessionDisclosure disclosure) {
    _epoch = epoch;
    _disclosure = disclosure;
  }
}

/// A successful quote's private feed link. No saved text or export grant is
/// retained: display resolves the approved range of the live source again.
class PocketSentQuoteLink {
  PocketSentQuoteLink._(this.sentTurnId, PocketTurn source, PocketQuote quote,
      this._owner, this._epoch, this._revision)
      : _source = WeakReference(source),
        sourceMessageId = quote.messageId,
        _part = quote.part,
        _start = quote.startUtf16,
        _end = quote.endUtf16,
        _expiresAt = PerlicaPocketMind.feelingSourceExpiry(source.user, source.at);

  final String sentTurnId, sourceMessageId;
  String get replyMessageId => '$sentTurnId:user';
  final WeakReference<PocketTurn> _source;
  final PocketQuotePart _part;
  final int _owner, _epoch, _start, _end;
  final String _revision;
  final int? _expiresAt;
  bool _discarded = false;
}

/// Isolated mobile Perlica. Only an explicitly admitted [send] or a manually
/// confirmed settings probe invokes a provider; agenda evaluation is local.
class PerlicaPocketController extends ChangeNotifier {
  PerlicaPocketController({
    PerlicaPocketBridge? bridge,
    PerlicaPocketMind? mind,
    PocketAgenda? agenda,
    DateTime Function()? now,
    this.inboxPreferences,
  }) : _bridge = bridge ?? PerlicaPocketBridge(),
       _mind = mind ?? PerlicaPocketMind(scope: _scope),
       _agenda = agenda ?? PocketAgenda(),
       _now = now ?? DateTime.now;

  static const _scope = 'perlica-private-mobile-v1';
  // Keep the Pocket native archive wire limit. A large optional attachment
  // must not cause a predictable failed commit to quarantine earlier history.
  static const _maxArchiveBytes = 2 * 1024 * 1024;
  static const _maxTransientStickers = 16;
  final PerlicaPocketBridge _bridge;
  final PerlicaPocketMind _mind;
  final PocketAgenda _agenda;
  final DateTime Function() _now;
  final PocketInboxPreferences? inboxPreferences;
  final List<PocketTurn> _archive = <PocketTurn>[];
  final List<PocketTurn> _transient = <PocketTurn>[];
  final Map<String, int> _epochs = <String, int>{};
  static int _nextOwner = 0;
  final int _owner = ++_nextOwner;
  Future<void> _writeQueue = Future<void>.value();
  Future<void>? _initializing;
  Completer<void>? _changeDone;
  String _provider = '';
  String _endpoint = '';
  String _model = '';
  String _revision = '';
  String _status = '未初始化';
  String? _activeId;
  _PocketModelProbe? _activeProbe;
  int _probeCounter = 0;
  int _version = 0;
  int _generation = 0;
  int _confirmationCounter = 0;
  int _localWrites = 0;
  int _storageEpoch = 0;
  bool _initialized = false;
  bool _configured = false;
  bool _history = false;
  bool _recall = false;
  bool _initiative = false;
  bool _changing = false;
  bool _needsConfirmation = true;
  bool _contextApproved = false;
  bool _suspended = false;
  bool _disposed = false;
  bool _archiveLoaded = false;
  bool _quarantined = false;
  bool _pendingTopicBoundary = false;
  bool _onceBarrier = false;
  bool _dismissedLocally = false;
  bool _plainTone = false;
  bool _disconnectUnconfirmed = false;
  int _recentContextEpoch = 0;
  int _recentPreviewNonce = 0;
  final Set<int> _discardedRecentPreviewNonces = <int>{};
  final Expando<PocketTurn> _selectedQuoteSources = Expando<PocketTurn>();
  final Set<PocketSentQuoteLink> _transientQuotes = <PocketSentQuoteLink>{};
  PocketRecentContextPreview? _lastRecentContextPreview;
  PocketSavedContextPreview? _lastSavedContextPreview;
  PocketRecentSessionGrant? _recentSessionGrant;
  PocketRecentSessionDisclosure? _latestRecentSessionDisclosure;

  bool get ready => !_disposed && _initialized && _configured && !_suspended && !_changing && !_disconnectUnconfirmed;
  bool get archiveUsableForLocalProjection => ready && _archiveUsable;
  bool localProjectionSourceIdentityIsCurrent(PocketTurn source) => ready &&
      _archiveUsable && _archive.any((row) => identical(row, source)) &&
      _epochs[source.id] == _storageEpoch && _mind.isRecentSourceCurrent(source.id);
  /// Current native revision for explicit, non-network draft actions only.
  String? get privateDraftRevision => ready && !busy && _revision.isNotEmpty ? _revision : null;

  bool get waitingForReply => _activeId != null;
  bool get busy => waitingForReply || _activeProbe != null || _changing || _localWrites != 0;
  bool get configured => _configured;
  bool get historyEnabled => _history;
  bool get canSendSticker => !_disposed && _initialized && !_suspended &&
      !_disconnectUnconfirmed && !busy;
  bool get canSaveSticker => canSendSticker && _archiveUsable;
  ({String revision, int version})? get backupArchiveVersion =>
      ready && _archiveUsable && !busy ? (revision: _revision, version: _version) : null;
  ({String revision, int version})? get restoreArchiveVersion =>
      _archive.isEmpty && _transient.isEmpty && !_pendingTopicBoundary ? backupArchiveVersion : null;
  /// Separate authorization to use a selected saved slice at the provider.
  bool get recallEnabled => _history && _recall && !_quarantined;
  bool get initiativeEnabled => _initiative;
  bool get needsConfirmation => _configured && _needsConfirmation;
  bool get contextApproved => ready && recallEnabled && _contextApproved;
  bool get canIncludeSavedContext => ready && recallEnabled && !_onceBarrier &&
      _activeArchive.any(_isTextTurn);

  PocketQuoteAuthority? _quoteAuthority() {
    final token = confirmationEpoch;
    // Quote authority is restricted to the current archive scope. Its IDs
    // stay local; they never become new user facts or provider metadata.
    if (token == null || !recallEnabled || _onceBarrier || busy) return null;
    return PocketQuoteAuthority(
      scope: _scope,
      currentTopic: 'epoch:$_storageEpoch',
      turnTopics: {for (final turn in _activeArchive) turn.id: 'epoch:$_storageEpoch'},
      archivedTurnIds: {
        for (final turn in _activeArchive)
          if (_isTextTurn(turn) && _mind.isRecentSourceCurrent(turn.id) &&
              !PerlicaPocketMind.hasExpiredFeeling(turn.user, turn.at, _now().millisecondsSinceEpoch))
            turn.id,
      },
      revision: token,
    );
  }

  PocketQuote? selectQuote(String messageId, {int startUtf16 = 0, int? endUtf16}) {
    final auth = _quoteAuthority();
    if (auth == null) return null;
    for (final turn in _activeArchive) {
      for (final part in PocketQuotePart.values) {
        if (messageId == '${turn.id}:${part.name}') {
          final quote = PocketQuote.select(turn: turn, part: part, authority: auth,
            startUtf16: startUtf16, endUtf16: endUtf16, now: _now()).quote;
          if (quote != null) _selectedQuoteSources[quote] = turn;
          return quote;
        }
      }
    }
    return null;
  }

  bool validQuote(PocketQuote quote) {
    final auth = _quoteAuthority();
    if (auth == null) return false;
    final source = _selectedQuoteSources[quote];
    return source != null && _quoteSourceIsCurrent(source, _storageEpoch, _revision) &&
        quote.revalidate(currentTurn: source, currentAuthority: auth, now: _now()) == null;
  }

  // Source liveness is independent of send permission: an approved one-shot
  // consumes its confirmation and closes the history gate before it dispatches.
  // The source row itself is immutable; an equal replacement is not the source.
  bool _quoteSourceIsCurrent(PocketTurn source, int epoch, String revision) =>
      !_disposed && _initialized && _configured && !_suspended && !_changing &&
      !_disconnectUnconfirmed && recallEnabled && epoch == _storageEpoch &&
      revision == _revision && _archiveUsable &&
      _archive.any((row) => identical(row, source)) &&
      _epochs[source.id] == _storageEpoch && _mind.isRecentSourceCurrent(source.id) &&
      !PerlicaPocketMind.hasExpiredFeeling(source.user, source.at, _now().millisecondsSinceEpoch);

  /// Local display only. Unlike [validQuote], this does not confer permission
  /// to export anything or bypass the post-send once barrier. A replaced
  /// source object is rejected even if it reuses the original row ID.
  PocketTurn? _liveSentQuoteSource(PocketSentQuoteLink link) {
    if (link._discarded || link._owner != _owner || !_transientQuotes.contains(link) ||
        !_transient.any((turn) => turn.id == link.sentTurnId)) return null;
    final source = link._source.target;
    return source != null && _quoteSourceIsCurrent(source, link._epoch, link._revision)
        ? source : null;
  }

  bool sentQuoteLinkIsCurrent(PocketSentQuoteLink link) =>
      _liveSentQuoteSource(link) != null;

  void discardSentQuoteLink(PocketSentQuoteLink link) {
    if (link._owner != _owner) return;
    link._discarded = true;
    _transientQuotes.remove(link);
  }

  bool sentQuoteLinkIsCurrentForReply(PocketSentQuoteLink link, String replyId) =>
      link.replyMessageId == replyId && sentQuoteLinkIsCurrent(link);

  String? sentQuoteExcerpt(PocketSentQuoteLink link) {
    final source = _liveSentQuoteSource(link);
    if (source == null) return null;
    final text = link._part == PocketQuotePart.user ? source.user : source.assistant;
    return text.substring(link._start, link._end);
  }

  Duration? sentQuoteTimeToExpiry(PocketSentQuoteLink link) {
    final expiry = link._expiresAt;
    return expiry == null ? null : Duration(milliseconds: expiry - _now().millisecondsSinceEpoch);
  }

  bool get canIncludeRecentContext => ready && recallEnabled && !_onceBarrier &&
      _recentContext(_now()).isNotEmpty;

  /// Source-ID-free disclosure for the optional automatic recent-session mode.
  /// It deliberately has no question/current draft; rows include the exact
  /// role and source labels that will be sent on each standard text turn.
  PocketRecentSessionDisclosure? recentSessionDisclosure() {
    if (!canIncludeRecentContext || busy) return null;
    final rows = _recentSessionRows();
    if (rows.isEmpty) return null;
    final disclosure = _newRecentSessionDisclosure(rows);
    _latestRecentSessionDisclosure = disclosure;
    return disclosure;
  }

  PocketRecentSessionDisclosure _newRecentSessionDisclosure(List<Map<String, String>> rows) =>
      PocketRecentSessionDisclosure._(
        rows,
        serializedUtf8Bytes(jsonEncode(rows)),
        _owner,
        _revision,
        _recentContextEpoch,
      );

  List<Map<String, String>> _recentSessionRows() {
    final now = _now();
    return PocketPersona.recentContextRows(_recentContext(now), plain: _plainTone,
      now: now, question: '本会话自动近期上下文选择展示问题')
        .map((row) => <String, String>{'role': row['role']!, 'text': row['content']!})
        .toList(growable: false);
  }

  bool recentSessionDisclosureIsCurrent(PocketRecentSessionDisclosure disclosure) {
    if (_disposed || busy || !identical(disclosure, _latestRecentSessionDisclosure) ||
        disclosure._discarded || disclosure._owner != _owner ||
        disclosure._revision != _revision || disclosure._epoch != _recentContextEpoch ||
        !canIncludeRecentContext || disclosure.bytes != serializedUtf8Bytes(jsonEncode(disclosure.rows))) {
      return false;
    }
    final current = _recentSessionRows();
    return current.isNotEmpty && _sameSavedRows(current, disclosure.rows);
  }

  /// Explicitly grants automatic recent context for this controller session.
  /// The caller must pass the exact immutable disclosure object returned by
  /// [recentSessionDisclosure].
  PocketRecentSessionGrant? grantRecentSession(PocketRecentSessionDisclosure disclosure) {
    if (!recentSessionDisclosureIsCurrent(disclosure)) return null;
    discardRecentSessionDisclosure(disclosure);
    final grant = PocketRecentSessionGrant._(_owner, _scope, _revision, disclosure, _recentContextEpoch);
    _recentSessionGrant = grant;
    return grant;
  }

  /// Computes the exact historical rows the persona formatter will place in
  /// an automatic request for [question]. This is a guarded local display
  /// projection, not a replacement or external export authorization.
  List<Map<String, String>> recentSessionQuestionRows(
      PocketRecentSessionGrant grant, String question, {bool plain = false}) {
    if (!recentSessionGrantIsCurrent(grant) || question.trim().isEmpty) {
      return const <Map<String, String>>[];
    }
    final now = _now();
    final rows = PocketPersona.recentContextRows(_recentContext(now),
        plain: plain || _plainTone || _plainStop.hasMatch(question),
        now: now, question: question).map((row) => <String, String>{
      'role': row['role']!, 'text': row['content']!,
    }).toList(growable: false);
    return _sameSavedRows(grant._disclosure.rows, rows)
        ? rows : const <Map<String, String>>[];
  }

  bool recentSessionGrantIsCurrent(PocketRecentSessionGrant grant) {
    if (!identical(grant, _recentSessionGrant) || grant._owner != _owner ||
        grant._scope != _scope || grant._revision != _revision ||
        grant._epoch != _recentContextEpoch || !canIncludeRecentContext) return false;
    return true;
  }

  void revokeRecentSessionGrant([PocketRecentSessionGrant? expected]) {
    if (expected != null && !identical(expected, _recentSessionGrant)) return;
    _recentSessionGrant = null;
    _latestRecentSessionDisclosure = null;
  }

  void _discardSentQuoteLinks() {
    for (final link in _transientQuotes) {
      link._discarded = true;
    }
    _transientQuotes.clear();
  }

  void _discardTransientTurns() {
    _transient.clear();
    _discardSentQuoteLinks();
  }

  void discardRecentSessionDisclosure(PocketRecentSessionDisclosure disclosure) {
    disclosure._discarded = true;
    if (identical(_latestRecentSessionDisclosure, disclosure)) {
      _latestRecentSessionDisclosure = null;
    }
  }

  static bool _isTextTurn(PocketTurn turn) => turn.userSticker == null && turn.assistantSticker == null &&
      turn.userVoice == null && turn.userPhoto == null;

  /// Opaque, local-only token. The UI must capture it when opening a consent
  /// dialog and pass back that exact value; it is never supplied to the provider.
  String? get confirmationEpoch => ready ? '$_owner:$_confirmationCounter' : null;
  int get savedTurnCount => _activeArchive.length;
  int get recentContextEpoch => _recentContextEpoch;
  /// Local serialized size only; this is a health signal, not permission to
  /// expose archive text or to promise that the next write will fit.
  int get archiveBytes => _archiveUsable ? serializedUtf8Bytes(_archiveDocument()) : 0;
  int get archiveLimitBytes => _maxArchiveBytes;
  bool get archiveNearLimit => archiveBytesNearLimit(archiveBytes, _maxArchiveBytes);
  /// Read-only sizing helper for tests; accepts exact encoded wire candidate
  /// data so UTF-8 accounting cannot be confused with Dart UTF-16 character
  /// counts. It does not commit, mutate, or return archive contents.
  static int serializedUtf8Bytes(String value) => utf8.encode(value).length;
  static bool archiveBytesNearLimit(int bytes, int limit) => bytes >= (limit * .85).floor();

  /// Exact-byte advisory preflight for one local text archive write. This does
  /// not reserve space or grant authority; callers must still use their normal
  /// per-operation confirmation and generation checks. Returns null if a
  /// conservative synthetic envelope cannot be built, allowing normal write
  /// rollback to remain the final protection rather than guessing.
  int? previewArchiveWriteBytes({required String user, required String assistant}) {
    if (!_archiveUsable || user.isEmpty || assistant.isEmpty ||
        _localWrites != 0 || busy) return null;
    try {
      final turn = PocketTurn(
        id: 'capacity-preflight', user: user, assistant: assistant,
        at: _now().millisecondsSinceEpoch,
      );
      return serializedUtf8Bytes(_archiveDocument(extra: turn));
    } catch (_) {
      return null;
    }
  }
  /// Builds an exact hypothetical *next stored row* size without changing the
  /// archive. Use this to test write limits and disclosure before asking a
  /// provider; it confers no permission and reserves no storage.
  int? previewArchiveTurnBytes({required String user, required String assistant}) {
    if (!_archiveUsable || user.isEmpty || assistant.isEmpty || busy || _localWrites != 0) return null;
    try {
      final candidate = PocketTurn(
        id: 'capacity-preview', user: user, assistant: assistant,
        at: _now().millisecondsSinceEpoch,
      );
      return serializedUtf8Bytes(_archiveDocument(extra: candidate));
    } catch (_) { return null; }
  }
  // Android currently rejects any historical messages absent history+recall.
  bool get hasShortContext => false;
  List<PocketEvidence> get evidence => _archiveUsable && _localWrites == 0 ? _mind.evidenceSnapshot() : const <PocketEvidence>[];
  List<PocketTaskSuggestion> get taskSuggestions => _archiveUsable && _localWrites == 0 ? _mind.taskSuggestions() : const <PocketTaskSuggestion>[];
  Future<void> get pendingWrites => _writeQueue;
  String get provider => _provider;
  String get endpoint => _endpoint;
  String get model => _model;
  String get status => _status;
  PocketAdmission admissionFor(String text) => pocketAdmission(text);
  List<PocketTurn> get turns {
    final visible = <PocketTurn>[if (_archiveUsable) ..._archive, ..._transient];
    visible.sort((a, b) {
      final byTime = a.at.compareTo(b.at);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
    return List<PocketTurn>.unmodifiable(visible);
  }

  bool get _archiveUsable => _history && _archiveLoaded && !_quarantined;
  List<PocketTurn> get _activeArchive => !_archiveUsable
      ? const <PocketTurn>[]
      : _archive.where((turn) => _epochs[turn.id] == _storageEpoch).toList(growable: false);

  Future<void> initialize() {
    if (_disposed || _changing) return Future<void>.value();
    final running = _initializing;
    if (running != null) return running;
    final completion = Completer<void>();
    _initializing = completion.future;
    unawaited(_readStatus().then<void>((_) => completion.complete(),
        onError: (Object error, StackTrace stack) => completion.completeError(error, stack)));
    return completion.future;
  }

  Future<void> _readStatus() async {
    final previousRevision = _revision;
    final wasReady = _initialized;
    _initialized = false;
    _rotateConfirmation();
    _invalidateActive();
    final generation = _generation;
    _status = '正在读取本机授权状态';
    _notify();
    try {
      await _writeQueue;
      if (!_current(generation)) return;
      final raw = await _bridge.status();
      if (!_current(generation)) return;
      _applyState(raw);
      if (_disconnectUnconfirmed && _configured) {
        _configured = false;
        _history = false;
        _recall = false;
        _initiative = false;
        _forgetArchive();
        _status = '原生撤权未确认；小佩保持停用';
        return;
      }
      _disconnectUnconfirmed = false;
      if (!wasReady || previousRevision != _revision || !_configured) {
        _revokeForegroundGrant();
        if (previousRevision != _revision) _discardTransientTurns();
      }
      if (_history && !_quarantined) await _loadArchive(generation);
      if (!_current(generation)) return;
      await _sealPendingTopic(generation);
      if (!_current(generation)) return;
      _initialized = true;
      _status = _readyStatus();
    } catch (_) {
      if (_current(generation)) {
        _configured = false;
        _history = false;
        _recall = false;
        _initiative = false;
        _needsConfirmation = true;
        _forgetArchive();
        _discardTransientTurns();
        _status = '本机小佩桥接不可用';
      }
    } finally {
      _initializing = null;
      _notify();
    }
  }

  /// Refresh the real pointer following an uncertain import. Never repeat the
  /// import or revive the consent attached to the previous archive.
  Future<void> refreshAfterUnconfirmedRestore() async {
    if (_disposed || _suspended) return;
    _revokeForegroundGrant();
    _invalidateActive();
    _discardTransientTurns();
    _forgetArchive();
    _initialized = false;
    final pending = _initializing;
    if (pending != null) await pending;
    if (!_disposed && !_suspended) await initialize();
  }

  Future<bool> reloadAfterRestore({required String revision, required int version}) async {
    await refreshAfterUnconfirmedRestore();
    return ready && _archiveUsable && _revision == revision && _version == version &&
        !_recall && !_initiative && !_contextApproved;
  }

  Future<void> configure({
    required String provider,
    required String endpoint,
    required String model,
    required String apiKey,
    required bool consent,
  }) async {
    final p = provider.trim();
    final e = endpoint.trim();
    final m = model.trim();
    if (!consent || p.isEmpty || m.isEmpty || apiKey.trim().isEmpty || !_safeEndpoint(e)) {
      if (!_disposed) {
        _status = '配置无效或未明确同意';
        _notify();
      }
      return;
    }
    await _change('正在保存已授权配置（不会发送测试请求）', (generation) async {
      final priorRevision = _revision;
      final raw = await _bridge.configure(provider: p, endpoint: e, model: m, apiKey: apiKey, revision: _revision);
      if (!_current(generation)) return;
      _applyState(raw);
      if (!_configured || _provider != p || _endpoint != e || _model != m || _revision.isEmpty || _revision == priorRevision) {
        throw const PocketBridgeException('invalid_reply');
      }
      _disconnectUnconfirmed = false;
      _archiveLoaded = false;
      _needsConfirmation = true;
      _discardTransientTurns();
      if (_history && !_quarantined) await _loadArchive(generation);
      if (!_current(generation)) return;
      await _sealPendingTopic(generation);
      if (!_current(generation)) return;
      _initialized = true;
      _status = _readyStatus();
    }, onFailure: () {
      _configured = false;
      _forgetArchive();
      _status = '配置保存未确认，小佩已停用外发';
    });
  }

  /// Call only after this specific settings action has been confirmed by the
  /// user, including each use of a saved key. An empty key explicitly means
  /// re-use of the Pocket key at the exact saved endpoint. A rejected,
  /// cancelled or empty discovery returns an empty list.
  Future<List<String>> discoverModels({required String endpoint, required String apiKey}) =>
      _runModelProbe(endpoint, apiKey, const <String>[], (revision, id) async {
        final models = await _bridge.discoverModels(
          revision: revision, id: id, endpoint: endpoint, apiKey: apiKey,
        );
        if (models.length > PerlicaPocketBridge.maxProbeModels) return const <String>[];
        return List<String>.unmodifiable(<String>{
          for (final model in models)
            if (PerlicaPocketBridge.validProbeModel(model, apiKey: apiKey)) model,
        });
      });

  /// Requires the same per-action user confirmation as [discoverModels].
  /// Sends only the native fixed synthetic prompt, never a turn or history.
  /// A rejected, cancelled or failed test returns false without altering consent.
  Future<bool> testModel({required String endpoint, required String apiKey, required String model}) =>
      !PerlicaPocketBridge.validProbeModel(model, apiKey: apiKey)
          ? Future<bool>.value(false)
          : _runModelProbe(endpoint, apiKey, false, (revision, id) => _bridge.testModel(
              revision: revision, id: id, endpoint: endpoint, apiKey: apiKey, model: model,
            ));

  static const _modelProbeTimeout = Duration(seconds: 20);
  static final _probeKey = RegExp(r'^[A-Za-z0-9._~+/=-]+$');
  static final _endpointAscii = RegExp(r'^[\x21-\x7e]+$');

  Future<T> _runModelProbe<T>(String endpoint, String apiKey, T failed,
      Future<T> Function(String revision, String id) action) async {
    if (_disposed || !_initialized || _initializing != null || _suspended ||
        _disconnectUnconfirmed || busy || !_validProbeEndpoint(endpoint) ||
        (apiKey.isEmpty ? !_configured || endpoint != _endpoint
            : apiKey.length > 8192 || !_probeKey.hasMatch(apiKey) || apiKey.trim() != apiKey)) {
      return failed;
    }
    final generation = _generation;
    final revision = _revision;
    final probeNumber = ++_probeCounter;
    final probe = _PocketModelProbe('model-$_owner-$probeNumber');
    _activeProbe = probe;
    _notify();
    bool isCurrent() => _activeProbe == probe && _current(generation) &&
        !_suspended && _revision == revision;
    var outcome = failed;
    try {
      if (!isCurrent()) return failed;
      final value = await Future.any<T>([
        action(revision, probe.id),
        probe.cancelled.future.then((_) => failed),
      ]).timeout(_modelProbeTimeout);
      if (isCurrent()) outcome = value;
    } on TimeoutException {
      if (isCurrent() && _cancelModelProbe()) _notify();
    } catch (_) {
      // Bridge already completed; do not replay or expose exception details.
    } finally {
      if (_activeProbe == probe) {
        _activeProbe = null;
        _notify();
      }
    }
    // A listener notified above can itself stop or switch configurations.
    return _current(generation) && !_suspended && _revision == revision &&
        _probeCounter == probeNumber ? outcome : failed;
  }

  /// Discard an in-flight probe when the settings draft or page changes, without
  /// changing ordinary chat consent, preferences, history or connection state.
  void cancelModelProbe() {
    _probeCounter++;
    if (_cancelModelProbe()) _notify();
  }

  bool _cancelModelProbe() {
    final probe = _activeProbe;
    if (probe == null) return false;
    _activeProbe = null;
    probe.cancelled.complete();
    unawaited(_bridge.cancelModelProbe(probe.id).catchError((Object _) {}));
    return true;
  }

  static bool _validProbeEndpoint(String endpoint) {
    if (endpoint.length > 4096 || !_endpointAscii.hasMatch(endpoint) ||
        endpoint.trim() != endpoint || endpoint.contains('\\') ||
        !endpoint.startsWith('https://') || !_safeEndpoint(endpoint)) return false;
    try {
      final uri = Uri.parse(endpoint);
      final path = Uri.decodeComponent(uri.path);
      return uri.toString() == endpoint && !uri.authority.contains('@') &&
          uri.port > 0 && uri.port <= 65535 && !path.contains('\\') && !uri.path.contains('//') &&
          !path.split('/').any((part) => part == '.' || part == '..') &&
          !path.codeUnits.any((c) => c < 0x20 || (c >= 0x7f && c <= 0x9f)) &&
          (uri.path.endsWith('/chat/completions') || uri.path.endsWith('/chat/completions/'));
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  Future<void> disconnect() => _change('正在断开', (generation) async {
    _recentContextEpoch++;
    _disconnectUnconfirmed = true;
    _configured = false;
    _recall = false;
    _initiative = false;
    _needsConfirmation = true;
    _discardTransientTurns();
    _forgetArchive();
    final raw = await _bridge.disconnect(_revision);
    if (!_current(generation)) return;
    _applyState(raw);
    if (_configured) throw const PocketBridgeException('invalid_reply');
    _disconnectUnconfirmed = false;
    _status = '已断开';
  }, onFailure: () {
    _configured = false;
    _initialized = false;
    _status = '已停用外发；原生撤权状态未确认';
  });

  Future<void> setHistory(bool enabled) async {
    if (!ready || enabled == _history) return;
    await _change('正在更新历史许可', (generation) async {
      final priorInitiative = _initiative;
      if (!enabled) {
        _history = false;
        _recall = false;
        _discardTransientTurns();
        _forgetArchive();
      }
      final raw = await _bridge.preferences(revision: _revision, history: enabled, recall: false, initiative: _initiative);
      if (!_current(generation)) return;
      final priorRevision = _revision;
      _applyState(raw);
      if (_history != enabled || _recall || _initiative != priorInitiative || _revision == priorRevision) {
        throw const PocketBridgeException('invalid_reply');
      }
      _recentContextEpoch++;
      if (_history && !_quarantined) await _loadArchive(generation);
      if (!_current(generation)) return;
      await _sealPendingTopic(generation);
      if (!_current(generation)) return;
      _status = _quarantined ? _quarantineMessage : (_history ? '本机历史已启用；未授权外发历史' : '本机历史已暂停');
    }, onFailure: () {
      _history = false;
      _recall = false;
      _forgetArchive();
      _status = '历史许可更新未确认，已按关闭处理';
    });
  }

  Future<void> setRecall(bool enabled) async {
    if (!ready || (enabled && !_archiveUsable) || enabled == _recall) return;
    await _preferences(recall: enabled, initiative: _initiative);
  }

  Future<void> setInitiative(bool enabled) async {
    if (!ready || enabled == _initiative) return;
    await _preferences(recall: _recall, initiative: enabled);
  }

  Future<void> _preferences({required bool recall, required bool initiative}) =>
      _change('正在更新偏好', (generation) async {
        if (!recall) _recall = false;
        if (!initiative) _initiative = false;
        final expectedHistory = _history;
        final expectedConfigured = _configured;
        final priorRevision = _revision;
        final raw = await _bridge.preferences(revision: _revision, history: _history, recall: recall, initiative: initiative);
        if (!_current(generation)) return;
        _applyState(raw);
        if (_history != expectedHistory || _configured != expectedConfigured ||
            _recall != (recall && expectedHistory) || _initiative != (initiative && expectedConfigured) ||
            _revision.isEmpty || _revision == priorRevision) {
          throw const PocketBridgeException('invalid_reply');
        }
        if (_recall != recall) _recentContextEpoch++;
        _status = '偏好已更新';
      }, onFailure: () {
        _recall = false;
        _initiative = false;
        _status = '偏好更新未确认，已按关闭处理';
      });

  Future<void> clearHistory() => _change('正在清除小佩历史', (generation) async {
    _recentContextEpoch++;
    _discardTransientTurns();
    _forgetArchive();
    final priorRevision = _revision;
    final priorVersion = _version;
    final priorConfigured = _configured;
    final priorHistory = _history;
    final priorRecall = _recall;
    final priorInitiative = _initiative;
    final raw = await _bridge.clearHistory(_revision);
    if (!_current(generation)) return;
    final version = raw['version'];
    if (version is! int || version != priorVersion + 1 || raw['revision'] is! String ||
        raw['revision'] == priorRevision || raw['configured'] != priorConfigured ||
        raw['history'] != priorHistory || raw['recall'] != priorRecall ||
        raw['initiative'] != priorInitiative) throw const PocketBridgeException('invalid_reply');
    _applyState(raw);
    _version = version;
    _storageEpoch = 0;
    _dismissedLocally = false;
    _quarantined = false;
    _pendingTopicBoundary = false;
    _archiveLoaded = _history;
    _status = '本机历史已清除';
  }, onFailure: () {
    _quarantine();
    _status = '删除未确认；历史已隔离';
  });

  Future<void> withdraw(String id) async {
    if (_disposed) return;
    _recentContextEpoch++;
    if (_transient.any((turn) => turn.id == id)) {
      _transient.removeWhere((turn) => turn.id == id);
      _revokeForegroundGrant();
      _status = '本机临时条目已隐藏';
      _notify();
      return;
    }
    if (!_archiveUsable || !_epochs.containsKey(id)) return;
    await _change('正在撤回本机条目', (generation) async {
      if (!_archiveUsable || !_epochs.containsKey(id)) return;
      final wasCurrent = _epochs[id] == _storageEpoch &&
          _archive.any((turn) => turn.id == id && turn.userSticker == null);
      _archive.removeWhere((turn) => turn.id == id);
      _epochs.remove(id);
      if (wasCurrent) {
        // Withdrawing a correction or a source may invalidate dependencies that
        // cannot safely be reconstructed from surviving text. Preserve the
        // other rows for local display, but seal their entire epoch for recall.
        _storageEpoch++;
        _mind.resumeFresh();
        _agenda.clear();
      }
      // Old epoch is never reassigned. A failed deletion is a quarantine, not
      // permission to rebuild the source or to expose the old native copy.
      final saved = await _commitArchive();
      if (!saved) _quarantine();
      if (!_current(generation)) return;
      _status = saved ? '本机条目已撤回' : '撤回未确认；历史已隔离';
    });
  }

  Future<void> newTopic() => _change('正在切换话题', (generation) async {
    _recentContextEpoch++;
    _onceBarrier = false;
    _discardTransientTurns();
    _dismissedLocally = false;
    _mind.resumeFresh();
    _agenda.clear();
    if (!_history) {
      _pendingTopicBoundary = true;
      _status = '已开始临时新话题；没有打开旧档案';
      return;
    }
    _storageEpoch++;
    final saved = await _commitArchive();
    if (!saved) _quarantine();
    if (!_current(generation)) return;
    _status = saved ? '已开始新话题' : '新话题标记未确认；旧历史已隔离';
  });

  /// A local-only post. Neither the image, an automatic description, nor a
  /// placeholder is sent to the provider or offered to the cognition engine.
  Future<bool> sendSticker(PocketSticker sticker, {bool once = false}) async {
    if (!canSendSticker) return false;
    final localOnly = once;
    if (!localOnly && !canSaveSticker) {
      _status = '本机档案不可写；可选择仅本次';
      _notify();
      return false;
    }
    final at = _now();
    final generation = ++_generation;
    final turn = PocketTurn(
      id: 'sticker-${at.microsecondsSinceEpoch}-$_owner-$generation',
      user: PocketSticker.localLabel,
      assistant: '',
      at: at.millisecondsSinceEpoch,
      userSticker: sticker,
    );
    if (localOnly) {
      if (_transient.where((row) => row.userSticker != null).length >=
          _maxTransientStickers) {
        _status = '本次会话的临时表情已满；可撤回表情或开始新话题';
        _notify();
        return false;
      }
      _transient.add(turn);
      _status = '表情仅在本机显示；未保存或外发';
      _notify();
      return true;
    }
    return _queueWrite(() async {
      if (!_current(generation) || !_archiveUsable || _suspended) return false;
      final data = _archiveDocument(extra: turn);
      if (utf8.encode(data).length > _maxArchiveBytes) {
        _status = '本机档案空间不足；可选择仅本次，已有历史未改动';
        return false;
      }
      // Do not publish the row until the durable commit acknowledges it.
      final saved = await _commitArchive(document: data);
      if (!saved) {
        _quarantine();
        _status = '表情保存结果未确认；历史已隔离，请勿重试';
        return false;
      }
      _archive.add(turn);
      _epochs[turn.id] = _storageEpoch;
      if (_current(generation)) _status = '表情已保存到本机；未外发';
      return true;
    });
  }

  /// Revoke the foreground grant and cancel the active request immediately.
  /// Widget teardown may defer only listener notification until the synchronous
  /// framework work has completed. A newer generation owns its own updates.
  Future<void> stop({bool deferNotification = false}) async {
    if (_disposed) return;
    _revokeForegroundGrant();
    _invalidateActive();
    _status = _suspended ? '后台暂停' : '已停止';
    if (deferNotification) {
      final generation = _generation;
      scheduleMicrotask(() {
        if (_current(generation)) _notify();
      });
    } else {
      _notify();
    }
  }

  Future<void> background() async {
    if (_disposed || _suspended) return;
    _suspended = true;
    await stop();
  }

  Future<void> resume() async {
    if (_disposed || !_suspended) return;
    _suspended = false;
    final pending = _initializing;
    if (pending != null) await pending;
    final changing = _changeDone;
    if (changing != null) await changing.future;
    if (!_disposed && !_suspended) await initialize();
  }

  List<PocketTurn> _recentContext(DateTime now) => _activeArchive.reversed
      .where((turn) => _mind.isRecentSourceCurrent(turn.id) &&
          PocketPersona.eligibleForRecentContext(turn, now: now))
      .take(2)
      .toList()
      .reversed
      .toList(growable: false);

  /// An immutable preview of the old message texts that would reach the
  /// provider. No attachment bytes, current message or system prompt here.
  List<String> recentContextPreview(String text) {
    if (!canIncludeRecentContext) return const [];
    final now = _now();
    final request = PocketPersona.messages(
      question: text,
      context: _recentContext(now),
      once: false,
      plain: _plainTone || _plainStop.hasMatch(text),
      now: now,
    );
    return List.unmodifiable(request.skip(1).take(request.length - 2)
        .map((row) => row['content']!));
  }

  PocketRecentContextPreview? recentContextDisclosure(String text, {bool plain = false}) {
    _lastRecentContextPreview = null;
    if (!canIncludeRecentContext || admissionFor(text) != PocketAdmission.ordinary ||
        pocketHasMemoryRefusal(text) || text.trim().isEmpty || busy) return null;
    final now = _now();
    final messages = PocketPersona.messages(question: text, context: _recentContext(now),
      once: false, plain: plain || _plainTone || _plainStop.hasMatch(text), now: now);
    final rows = _savedRows(messages);
    if (rows.isEmpty || messages.last['content'] != text) return null;
    final result = PocketRecentContextPreview._(++_recentPreviewNonce, _owner,
      _recentContextEpoch, _revision, text, rows, serializedUtf8Bytes(jsonEncode(rows)));
    _lastRecentContextPreview = result;
    return result;
  }

  void discardRecentContextDisclosure(PocketRecentContextPreview preview) {
    if (identical(_lastRecentContextPreview, preview)) {
      _lastRecentContextPreview = null;
    }
    _discardedRecentPreviewNonces.add(preview.nonce);
    if (_discardedRecentPreviewNonces.length > 64) {
      _discardedRecentPreviewNonces.remove(_discardedRecentPreviewNonces.first);
    }
  }

  /// Pure revalidation for an open disclosure popup. Unlike issuing a preview,
  /// this never replaces `_lastRecentContextPreview` or rotates its identity.
  bool recentDisclosureStillCurrent(PocketRecentContextPreview preview, String text) =>
      _recentDisclosureCurrentRows(preview, text);

  bool _recentDisclosureCurrent(PocketRecentContextPreview preview, String text,
      List<Map<String, String>> messages) => identical(preview, _lastRecentContextPreview) &&
      preview.owner == _owner && preview.revision == _revision &&
      preview.epoch == _recentContextEpoch && preview.question == text &&
      !_discardedRecentPreviewNonces.contains(preview.nonce) &&
      preview.rows.isNotEmpty && preview.bytes == serializedUtf8Bytes(jsonEncode(preview.rows)) &&
      messages.last['content'] == text && _sameSavedRows(_savedRows(messages), preview.rows);

  bool _recentDisclosureCurrentRows(PocketRecentContextPreview preview, String text) {
    if (!identical(preview, _lastRecentContextPreview) || preview.owner != _owner ||
        preview.revision != _revision || preview.epoch != _recentContextEpoch ||
        _discardedRecentPreviewNonces.contains(preview.nonce) ||
        preview.question != text || !preview.rows.isNotEmpty || !canIncludeRecentContext || busy) return false;
    final now = _now();
    final messages = PocketPersona.messages(question: text, context: _recentContext(now),
      once: false, plain: _plainTone || _plainStop.hasMatch(text), now: now);
    return preview.bytes == serializedUtf8Bytes(jsonEncode(preview.rows)) &&
        messages.last['content'] == text && _sameSavedRows(_savedRows(messages), preview.rows);
  }

  /// Builds exactly the historical message rows sent by an ordinary saved-
  /// context request. The preview is disclosure only and carries no source IDs.
  PocketSavedContextPreview? savedContextPreview(String text, {bool plain = false}) {
    _lastSavedContextPreview = null;
    final epoch = confirmationEpoch;
    if (epoch == null || busy || !canIncludeSavedContext ||
        admissionFor(text) != PocketAdmission.ordinary ||
        pocketHasMemoryRefusal(text) || _onceBarrier || text.trim().isEmpty) return null;
    final messages = _savedContextMessages(text, plain: plain, now: _now());
    final rows = _savedRows(messages);
    if (epoch != confirmationEpoch || busy || !_archiveUsable ||
        rows.isEmpty || messages.last['content'] != text) return null;
    final preview = PocketSavedContextPreview._(
      controllerToken: '$_owner:$_storageEpoch:$_revision',
      confirmationEpoch: epoch,
      nativeRevision: _revision,
      archiveEpoch: _storageEpoch,
      archiveVersion: _version,
      question: text,
      rows: rows,
    );
    _lastSavedContextPreview = preview;
    return preview;
  }

  /// Discards only this dialog's preview. A late UI finally block must not
  /// revoke a replacement dialog's preview or alter other consent.
  void discardSavedContextPreview(PocketSavedContextPreview preview) {
    if (identical(_lastSavedContextPreview, preview)) _lastSavedContextPreview = null;
  }

  List<Map<String, String>> _savedContextMessages(String text, {
    required bool plain, required DateTime now,
  }) => PocketPersona.messages(
    question: text,
    context: _mind.prepareContext(_activeArchive.where(_isTextTurn).toList(), text, recall: true),
    once: false, plain: plain || _plainTone || _plainStop.hasMatch(text), now: now,
  );

  static List<Map<String, String>> _savedRows(List<Map<String, String>> messages) =>
      messages.skip(1).take(messages.length - 2).map((row) =>
        <String, String>{'role': row['role']!, 'text': row['content']!}).toList(growable: false);

  bool _savedPreviewMatchesArchive(PocketSavedContextPreview preview, String text) =>
      preview.question == text && preview.controllerToken == '$_owner:$_storageEpoch:$_revision' &&
      preview.nativeRevision == _revision && preview.archiveEpoch == _storageEpoch &&
      preview.archiveVersion == _version && preview.rows.isNotEmpty;

  static bool _savedPreviewMatchesMessages(PocketSavedContextPreview preview,
      List<Map<String, String>> messages) {
    final rows = _savedRows(messages);
    return messages.last['content'] == preview.question && _sameSavedRows(rows, preview.rows) &&
        utf8.encode(jsonEncode(rows)).length == preview.contextBytes;
  }

  /// Saved context always requires a matching per-send preview and explicit
  /// confirmation. A foreground grant never substitutes for this disclosure.
  Future<bool> send(
    String text, {
    bool once = false,
    bool confirmExternal = false,
    String? externalEpoch,
    String? confirmedText,
    bool includeContext = false,
    PocketSavedContextPreview? confirmedSavedContext,
    List<String>? confirmedRecentContext,
    int? confirmedRecentContextEpoch,
    PocketRecentContextPreview? confirmedRecentPreview,
    PocketRecentSessionGrant? recentSessionGrant,
    bool rememberExternal = false,
    bool plain = false,
    PocketVoiceClip? voiceClip,
    PocketPhoto? photo,
    PocketPhoto? confirmedPhoto,
    PocketQuote? quote,
    PocketQuote? confirmedQuote,
    PocketReplyStickerBundle? replyStickers,
    PocketReplyStickerBundle? confirmedReplyStickers,
    void Function(String id, String text)? onAcceptedTextReply,
    ValueChanged<PocketSentQuoteLink>? onAcceptedQuote,
    VoidCallback? onUnconfirmedTextRequest,
  }) async {
    final epoch = confirmationEpoch;
    if (epoch == null || busy || text.trim().isEmpty) return false;
    final autoRecent = recentSessionGrant != null;
    if (autoRecent && (!recentSessionGrantIsCurrent(recentSessionGrant!) ||
        confirmedRecentContext != null || confirmedRecentPreview != null ||
        confirmedRecentContextEpoch != null || once || includeContext ||
        quote != null || photo != null || voiceClip != null ||
        replyStickers != null || admissionFor(text) != PocketAdmission.ordinary)) {
      _status = '近期会话授权已变化或范围冲突；未发送';
      _notify();
      return false;
    }
    final admission = admissionFor(text);
    if (admission == PocketAdmission.blocked) {
      _status = '内容可能拒绝外发或涉及凭据；未发送';
      _notify();
      return false;
    }
    if (admission == PocketAdmission.isolated && !once) {
      _status = '这段文字不能并入普通会话；若确需外发，请主动选「仅本次」后再确认';
      _notify();
      return false;
    }
    final recent = confirmedRecentContext ?? (autoRecent
        ? recentSessionGrant!._disclosure.rows.map((row) => row['text']!).toList(growable: false)
        : null);
    if (once && recent != null) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      _status = '仅本次且不保存的消息不会加载旧上下文；未发送';
      _notify();
      return false;
    }
    if (recent != null && !autoRecent && (confirmedRecentPreview == null || confirmedRecentContextEpoch == null)) {
      _status = '近期上下文必须通过当前预览对象和授权代次确认；未发送';
      _notify();
      return false;
    }
    if (includeContext && (confirmedSavedContext == null ||
        !identical(confirmedSavedContext, _lastSavedContextPreview) || once || recent != null || quote != null ||
        photo != null || voiceClip != null || replyStickers != null || !confirmExternal ||
        confirmedText != text || admission != PocketAdmission.ordinary ||
        pocketHasMemoryRefusal(text) || !canIncludeSavedContext ||
        confirmedSavedContext.confirmationEpoch != epoch ||
        !_savedPreviewMatchesArchive(confirmedSavedContext, text))) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      _status = '保存上下文预览已变化或确认不匹配；未发送';
      _notify();
      return false;
    }
    if (replyStickers != null && (!once || replyStickers.isEmpty ||
        !identical(replyStickers, confirmedReplyStickers) || !confirmExternal ||
        confirmedText != text || recent != null || includeContext || quote != null ||
        photo != null || voiceClip != null || admission != PocketAdmission.ordinary ||
        pocketHasMemoryRefusal(text))) {
      _status = '请单独确认本轮内置表情；不带旧资料或附件';
      _notify();
      return false;
    }
    if (quote != null && (!once || !confirmExternal || confirmedText != text ||
        !identical(confirmedQuote, quote) || !validQuote(quote) ||
        includeContext || recent != null || photo != null || voiceClip != null ||
        admission != PocketAdmission.ordinary || pocketHasMemoryRefusal(text))) {
      _status = '引用内容或权限已变化，请重新选择并确认；未发送';
      _notify();
      return false;
    }
    if (recent != null && (once || includeContext || recent.isEmpty ||
        !confirmExternal || confirmedText != text || !canIncludeRecentContext)) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      if (recent != null && (once || includeContext)) {
        _status = '近期上下文不支持仅本次、长期记录或附件范围；未发送';
        _notify();
      }
      return false;
    }
    if (recent != null && !autoRecent && (confirmedRecentPreview == null ||
        !_recentDisclosureCurrentRows(confirmedRecentPreview, text))) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      _status = '近期上下文预览已变化；未发送';
      _notify();
      return false;
    }
    if (recent != null && !autoRecent && confirmedRecentContextEpoch != null &&
        confirmedRecentContextEpoch != _recentContextEpoch) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      _status = '近期上下文已变化；请重新预览和确认';
      _notify();
      return false;
    }
    if (voiceClip != null && (!confirmExternal || confirmedText != text ||
        includeContext || recent != null)) return false;
    if (photo != null && (voiceClip != null || !confirmExternal ||
        confirmedText != text || !identical(confirmedPhoto, photo) ||
        includeContext || recent != null || !once)) {
      _status = '请单独确认本次图文（不保存、不带历史）';
      _notify();
      return false;
    }
    final includesSavedContext = includeContext;
    var storedStandard = false;
    final began = _now();
    // Keep the source identities that authorized an automatic recent request
    // local to this attempt.  A successful commit may teach PocketMind that
    // one of those sources was superseded; that must revoke the live session
    // grant rather than silently rolling it forward from stale material.
    final recentSources = recent == null ? const <PocketTurn>[] : _recentContext(began);
    final prospectivePlain = _plainStop.hasMatch(text);
    final ordinaryMessages = includesSavedContext
        ? _savedContextMessages(text, plain: plain, now: began)
        : PocketPersona.messages(
      question: text,
      context: recentSources,
      once: once,
      plain: plain || _plainTone || prospectivePlain,
      now: began,
      explicitQuote: quote != null,
    );
    if (autoRecent) {
      final frozen = recentSessionGrant!._disclosure.rows;
      final body = _savedRows(ordinaryMessages);
      if (!_sameSavedRows(frozen, body)) {
        _status = '当前问题的近期上下文与授权披露不一致；未发送，请重新授权';
        _notify();
        return false;
      }
    }
    final messages = replyStickers != null ? <Map<String, String>>[
      {'role': 'system', 'content': '${ordinaryMessages.first['content']}\n${replyStickers.promptInstruction}'},
      ...ordinaryMessages.skip(1),
    ] : quote == null ? ordinaryMessages : <Map<String, String>>[
      // The approved quote is a single context message. Native history+recall
      // remains the last gate; the current question stays separate and exact.
      ...ordinaryMessages.take(1),
      {'role': quote.part == PocketQuotePart.user ? 'user' : 'assistant', 'content': quote.wireText},
      ordinaryMessages.last,
    ];
    if (includesSavedContext) {
      final preview = confirmedSavedContext!;
      if (busy || !identical(_lastSavedContextPreview, preview) || preview.confirmationEpoch != confirmationEpoch ||
          !_savedPreviewMatchesArchive(preview, text) || !_savedPreviewMatchesMessages(preview, ordinaryMessages)) {
        _status = '保存上下文预览已变化；未发送';
        _notify();
        return false;
      }
    }
    if (recent != null && !autoRecent && !listEquals(recent,
        messages.skip(1).take(messages.length - 2).map((row) => row['content']!).toList())) {
      if (confirmedRecentPreview case final preview?) discardRecentContextDisclosure(preview);
      _status = '所选近期上下文已变化，请重新确认';
      _notify();
      return false;
    }
    final includesHistory = messages.length > 2;
    if ((externalEpoch != null && externalEpoch != epoch) ||
        (confirmExternal && externalEpoch != epoch) ||
        (confirmExternal && ((once && confirmedText == null) ||
            (confirmedText != null && confirmedText != text))) ||
         ((_needsConfirmation || once || autoRecent || (includesHistory && !contextApproved)) &&
            !confirmExternal)) {
      _status = '请重新确认当前配置和本次文本外发范围';
      _notify();
      return false;
    }
    if (voiceClip != null && !once && _archiveUsable) {
      final probe = PocketTurn(id: 'preflight-voice', user: text, assistant: '…',
          at: began.millisecondsSinceEpoch, userVoice: voiceClip);
      if (utf8.encode(_archiveDocument(extra: probe)).length > _maxArchiveBytes) {
        _status = '录音超出本机档案剩余空间；可选择仅本次';
        _notify();
        return false;
      }
    }
    if (photo != null && _transient.where((turn) => turn.userPhoto != null).length >= 4) {
      _status = '本机临时图片已满，可撤回旧图片后再发送';
      _notify();
      return false;
    }
    final revision = _revision;
    final quoteStorageEpoch = _storageEpoch;
    final quoteSourceSnapshot = quote == null ? null : _selectedQuoteSources[quote];
    final quoteAuthority = quote == null ? null : _quoteAuthority();
    if (quote != null && (quoteSourceSnapshot == null ||
        !_quoteSourceIsCurrent(quoteSourceSnapshot, quoteStorageEpoch, revision) ||
        quoteAuthority == null ||
        quote.revalidate(currentTurn: quoteSourceSnapshot,
            currentAuthority: quoteAuthority, now: _now()) != null)) {
      _status = '引用来源或权限在提交前已变化；未发送';
      _notify();
      return false;
    }
    // Every admitted dispatch consumes the current dialog token, even if the
    // reply is empty, the bridge fails, or history is disabled. The frozen
    // preview and source below remain bound to this in-flight request only.
    _rotateConfirmation();
    final generation = ++_generation;
    final id = '${began.microsecondsSinceEpoch}-$generation';
    _activeId = id;
    final consumedCounter = _confirmationCounter;
    bool requestStillCurrent() => _current(generation) && _activeId == id &&
        _confirmationCounter == consumedCounter && _initialized && _configured &&
        !_suspended && !_changing && !_disconnectUnconfirmed && _revision == revision;
    bool quoteStillCurrent() => requestStillCurrent() && quoteSourceSnapshot != null &&
        _quoteSourceIsCurrent(quoteSourceSnapshot, quoteStorageEpoch, revision);
    if (confirmExternal && !once) _needsConfirmation = false;
    if (confirmExternal && rememberExternal && includesSavedContext && savedTurnCount > 0) {
      _contextApproved = true;
    }
    if (once) {
      _onceBarrier = true;
      revokeRecentSessionGrant();
    }
    _status = '正在请求已配置的外接模型';
    _notify();
    // This signal concerns the chat bridge only, not a later archive or UI
    // failure. An unconfirmed reply does not prove the provider saw nothing.
    var awaitingBridgeReply = false;
    void reportUnconfirmedTextRequest() {
      if (!_current(generation) || _activeId != id || _suspended ||
          _confirmationCounter != consumedCounter || includesHistory ||
          quote != null || photo != null || voiceClip != null ||
          replyStickers != null || onAcceptedTextReply != null) return;
      _needsConfirmation = true;
      try { onUnconfirmedTextRequest?.call(); } catch (_) { /* optional notice */ }
    }
    try {
      // Synchronous listeners above can revoke a just-consumed approval (for
      // example, withdrawing a transient row). Do not let re-entrant edits
      // authorize this request before its first bridge invocation.
      if (!requestStillCurrent()) {
        if (_current(generation)) _status = '请求权限在发送前变化；未发送';
        return false;
      }
      if (recent != null && autoRecent) {
        final grant = recentSessionGrant!;
        final exactRecentNow = recentSessionQuestionRows(grant, text, plain: plain);
        if (!_current(generation) || _activeId != id || _suspended ||
            _confirmationCounter != consumedCounter ||
            !recentSessionGrantIsCurrent(grant) ||
            !_sameSavedRows(_savedRows(messages), exactRecentNow)) {
          _status = '近期会话披露在发送前已变化；未发送';
          return false;
        }
      } else if (recent != null) {
        final exactRecentNow = recentContextPreview(text);
        if (!_current(generation) || _activeId != id || _suspended ||
            _confirmationCounter != consumedCounter ||
            (confirmedRecentContextEpoch != null && confirmedRecentContextEpoch != _recentContextEpoch) ||
            !_sameStrings(recent, exactRecentNow)) {
          _status = '近期上下文在发送前变化；未发送';
          return false;
        }
      }
      if (includesSavedContext) {
        // notifyListeners above is synchronous and can withdraw a source,
        // revoke consent, or start a configuration change. A transient-row
        // withdrawal also rotates confirmation without changing generation.
        final preview = confirmedSavedContext!;
        bool stillAuthorized() => _current(generation) && _activeId == id && ready &&
            _confirmationCounter == consumedCounter && canIncludeSavedContext &&
            _savedPreviewMatchesArchive(preview, text);
        if (!stillAuthorized()) return false;
        final currentMessages = _savedContextMessages(text, plain: plain, now: _now());
        if (!stillAuthorized()) return false;
        if (!_savedPreviewMatchesMessages(preview, currentMessages)) {
          _revokeForegroundGrant();
          _status = '保存上下文预览已变化；未发送';
          return false;
        }
      }
      if (quote != null && !quoteStillCurrent()) {
        _status = '引用来源或权限在发送前已变化；未发送';
        return false;
      }
      awaitingBridgeReply = true;
      final reply = photo != null ? await _bridge.chatPhoto(
        revision: revision, id: id,
        system: messages.first['content']!, text: messages.last['content']!,
        mime: photo.mime, base64: photo.base64,
      ) : await _bridge.chat(
        revision: revision,
        id: id,
        messages: messages,
        includeContext: includesHistory,
      );
      awaitingBridgeReply = false;
      if (!_current(generation) || _activeId != id || _suspended) return false;
      if (reply.trim().isEmpty) {
        _status = '模型返回空内容';
        reportUnconfirmedTextRequest();
        return false;
      }
      final displayed = replyStickers?.parseAssistantReply(reply, approved: true);
      final turn = PocketTurn(id: id, user: text, assistant: displayed?.text ?? reply,
          kind: PocketTurnKind.ordinary,
          at: _now().millisecondsSinceEpoch, userVoice: voiceClip, userPhoto: photo,
          assistantSticker: displayed?.sticker);
      void acceptedText() {
        if (_current(generation) && !includesHistory && admission == PocketAdmission.ordinary &&
            _isTextTurn(turn) && replyStickers == null) {
          try { onAcceptedTextReply?.call(id, turn.assistant); } catch (_) { /* optional output */ }
        }
      }
      if (quote != null) {
        if (!quoteStillCurrent()) {
          _status = '引用来源或权限在请求等待期间已变化；回复已丢弃';
          return false;
        }
        _transient.add(turn);
        _status = '已发送引用回复；仅在当前会话临时显示';
        if (onAcceptedQuote != null) {
          final link = PocketSentQuoteLink._(
            id, quoteSourceSnapshot!, quote, _owner, quoteStorageEpoch, revision,
          );
          _transientQuotes.add(link);
          try {
            onAcceptedQuote(link);
          } catch (_) {
            discardSentQuoteLink(link); // Optional local view failed to consume it.
          }
        }
        return true;
      }
      if (!once && _archiveUsable) {
        final saved = await _queueWrite(() async {
          if (!_current(generation) || !_archiveUsable) return false;
          final priorMind = _mind.exportState();
          _archive.add(turn);
          _epochs[id] = _storageEpoch;
          if (_isTextTurn(turn)) _mind.onTurnCommitted(turn);
          final document = _archiveDocument();
          // The new row can itself exceed the archive budget, independently
          // of app/network failures. Keep the prior archive available.
          if (utf8.encode(document).length > _maxArchiveBytes) {
            _archive.removeLast();
            _epochs.remove(id);
            _rebuildMind(priorMind);
            return false;
          }
          final saved = await _commitArchive(document: document);
          if (!saved) {
            _archive.removeWhere((row) => row.id == id);
            _epochs.remove(id);
            _rebuildMind(priorMind);
            _quarantine();
            return false;
          }
          if (!_current(generation)) {
            // The native CAS may already have committed while stop/background
            // invalidated this request. Remove the staged late turn from both
            // in-memory state and the next compensating archive commit; never
            // expose or retain an unapproved late result.
            _archive.removeWhere((row) => row.id == id);
            _epochs.remove(id);
            _rebuildMind(priorMind);
            // The first CAS may already have committed while stop/background
            // invalidated this request.  If the same native revision and CAS
            // watermark still own the archive, commit the exact old state as a
            // compensation.  This writes no model request and is serialized by
            // the same queue.  A changed authorization/revision must never be
            // overwritten by a late compensation; quarantine instead.
            final savedRevision = revision;
            final savedVersion = _version;
            final currentState = await _bridge.status();
            final sameLease = currentState['revision'] == savedRevision &&
                currentState['configured'] == true && currentState['history'] == true &&
                _revision == savedRevision && _history && !_quarantined;
            final compensated = sameLease && await _commitArchive() && _version == savedVersion + 1;
            if (!compensated) _quarantine();
            return false;
          }
          return true;
        });
        if (!_current(generation)) return false;
        if (!saved) {
          if (_quarantined) {
            _status = '收到回复；保存未确认，未显示或用于学习';
            return false;
          }
          _transient.add(turn);
          _status = '收到回复；档案容量不足，本轮仅暂时显示，未用于学习';
          acceptedText();
          return true;
        }
        storedStandard = true;
      } else {
        _transient.add(turn);
      }
      if (!once) {
        _onceBarrier = false;
        if (prospectivePlain) _plainTone = true;
      }
      // Only a stored reply under this same, live grant may advance it. A
      // different scope or a correction that supersedes a source requires a
      // fresh approval; source IDs stay local and never cross the bridge.
      if (storedStandard) {
        if (recent != null) {
          _recentContextEpoch++;
          _latestRecentSessionDisclosure = null;
          _lastRecentContextPreview = null;
          final grant = recentSessionGrant;
          if (grant != null && identical(_recentSessionGrant, grant) &&
              recentSources.every((turn) => _mind.isRecentSourceCurrent(turn.id))) {
            final nextRows = _recentSessionRows();
            if (nextRows.isNotEmpty) {
              grant._moveToEpoch(_recentContextEpoch, _newRecentSessionDisclosure(nextRows));
            } else {
              revokeRecentSessionGrant();
            }
          } else {
            revokeRecentSessionGrant();
          }
        } else if (_recentSessionGrant != null) {
          revokeRecentSessionGrant();
        }
      }
      _status = _quarantined ? '收到回复；隔离的历史未读取或写入' : '完成';
      acceptedText();
      return true;
    } catch (_) {
      if (_current(generation)) _status = '请求失败；未自动重试';
      if (awaitingBridgeReply) reportUnconfirmedTextRequest();
      return false;
    } finally {
      if (_activeId == id) {
        _activeId = null;
        _notify();
      }
    }
  }

  static bool _sameSavedRows(List<Map<String, String>> a, List<Map<String, String>> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i]['role'] != b[i]['role'] || a[i]['text'] != b[i]['text'] ||
          a[i].length != 2 || b[i].length != 2) return false;
    }
    return true;
  }

  static bool _sameStrings(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void feedback(String turnId, String feedback) {
    if (!ready || busy || !_archiveUsable || _epochs[turnId] != _storageEpoch) {
      if (!_disposed) {
        _status = '反馈未纳入学习：该回合不在当前已保存话题';
        _notify();
      }
      return;
    }
    final value = switch (feedback) {
      'helpful' || 'correct' => '这样有帮助，可以继续',
      'not_helpful' || 'incorrect' => '不对，别这样',
      'stop' => '停止，不要再这样',
      _ => null,
    };
    if (value == null) return;
    final generation = _generation;
    _status = '反馈正在保存';
    _notify();
    unawaited(_queueWrite(() async {
      if (!_current(generation) || !_archiveUsable || _epochs[turnId] != _storageEpoch) return false;
      _mind.onFeedback(turnId, value);
      final accepted = _mind.evidenceSnapshot().any((row) =>
          row.kind == PocketEvidenceKind.feedback && row.sourceTurnId == turnId &&
          row.scope == _scope && row.state == PocketEvidenceState.current);
      if (!accepted) {
        _status = '反馈未纳入学习：无可核对的任务依据';
        _notify();
        return false;
      }
      final saved = await _commitArchive();
      if (!saved) _quarantine();
      if (_current(generation)) {
        _status = saved ? '反馈已保存' : '反馈保存未确认；历史已隔离';
        _notify();
      }
      return saved;
    }));
  }

  PocketInitiativeCandidate? get initiativeCandidate {
    if (!ready || !_archiveUsable || _dismissedLocally || busy || _onceBarrier) return null;
    return _bindInitiativeCandidate(_agenda.choose(
      evidence: evidence, now: _now(), scope: _scope, enabled: _initiative,
      foreground: !_suspended, busy: busy,
    ));
  }

  /// Re-resolves a proposed foreground prompt against the current native
  /// archive epoch immediately before showing its source. This is a local
  /// review only; it never builds provider messages or grants network access.
  PocketInitiativeReview? reviewInitiative(PocketInitiativeCandidate candidate) {
    if (!ready || !_archiveUsable || busy || !_initiative || _dismissedLocally || _onceBarrier) return null;
    // Unlike the presentation getter, review must be able to inspect the exact
    // candidate that has just been shown.  This bypasses only the agenda's
    // shown-fingerprint suppression; all other eligibility checks remain live.
    final now = _now();
    final current = _bindInitiativeCandidate(_agenda.choose(
      evidence: evidence,
      now: now,
      scope: _scope,
      enabled: _initiative,
      foreground: !_suspended,
      busy: false,
      includeShown: true,
    ));
    if (!_sameCandidate(current, candidate)) return null;
    // New candidates carry a structured source handle.  Keep parsing the old
    // display field for snapshots produced before sourceId was introduced.
    final evidenceId = candidate.sourceId?.trim().isNotEmpty == true
        ? candidate.sourceId!.trim()
        : RegExp(r'(?:^|;)来源ID：([^;]+)').firstMatch(candidate.source)?.group(1)?.trim();
    if (evidenceId == null || evidenceId.isEmpty || evidenceId.contains(';')) return null;
    final row = evidence.where((item) => item.id == evidenceId &&
        item.scope == _scope && item.state == PocketEvidenceState.current &&
        item.kind == PocketEvidenceKind.workGoal && item.at <= now.millisecondsSinceEpoch &&
        (item.expiryAt == null || item.expiryAt! > now.millisecondsSinceEpoch)).firstOrNull;
    if (row == null || row.sourceTurnId.isEmpty ||
        _epochs[row.sourceTurnId] != _storageEpoch) return null;
    if (!_initiativeSourceMatches(row, now.millisecondsSinceEpoch)) return null;
    final source = _activeArchive.where((turn) => turn.id == row.sourceTurnId &&
        turn.kind == PocketTurnKind.ordinary && _isTextTurn(turn)).firstOrNull;
    if (source == null || !PerlicaPocketMind.safeInitiativeSource(source.user) ||
        !_initiativeSourceTextMatches(row, source.user)) return null;
    return PocketInitiativeReview(
      title: candidate.title,
      prompt: candidate.text,
      sourceId: row.id,
      sourceTurnId: row.sourceTurnId,
      sourceText: PerlicaPocketMind.initiativeExcerpt(source.user),
      at: row.at,
      expiryAt: row.expiryAt,
      expiresAt: _reviewExpiry(row, now.millisecondsSinceEpoch),
    );
  }

  /// Ensures a held candidate cannot reveal a source after a newer correction
  /// or replacement evidence row became current under the same topic.
  bool _initiativeSourceMatches(PocketEvidence row, int nowMs) {
    if (!_mind.isRecentSourceCurrent(row.sourceTurnId)) return false;
    final sameTopic = evidence.where((item) =>
        item.kind == PocketEvidenceKind.workGoal && item.scope == _scope &&
        item.state == PocketEvidenceState.current && item.topic == row.topic &&
        item.at <= nowMs && (item.expiryAt == null || item.expiryAt! > nowMs));
    for (final item in sameTopic) {
      if (item.id == row.id) continue;
      if (item.at > row.at || (item.at == row.at && item.id != row.id)) return false;
    }
    return true;
  }

  static int _reviewExpiry(PocketEvidence row, int nowMs) {
    final sourceExpiry = row.expiryAt ?? row.at + const Duration(days: 7).inMilliseconds;
    final hard = nowMs + const Duration(seconds: 60).inMilliseconds;
    return sourceExpiry < hard ? sourceExpiry : hard;
  }

  bool _initiativeSourceTextMatches(PocketEvidence row, String source) {
    // The agenda stores only a generic candidate plus one opaque source ID.
    // Reconstruct its narrow source phrase from that turn; never accept a
    // candidate whose source came from a superseded topic/current snapshot.
    final normalized = source.toLowerCase();
    final topic = row.topic.trim().toLowerCase();
    final requirement = row.text.trim().toLowerCase();
    if (topic.isEmpty || requirement.isEmpty) return false;
    return normalized.contains(requirement) &&
        (!normalized.contains('《') || normalized.contains(topic)) &&
        !source.contains('\uFFFD') && !source.contains('[[') && !source.contains(']]');
  }

  Future<bool> initiativeShown(PocketInitiativeCandidate candidate) async {
    final current = initiativeCandidate;
    if (!_sameCandidate(current, candidate)) return false;
    var admitted = false;
    await _change('正在记录主动建议', (generation) async {
      if (!_archiveUsable || !_initiative || _suspended || _dismissedLocally) return;
      final now = _now();
       final latest = _bindInitiativeCandidate(_agenda.choose(evidence: evidence, now: now, scope: _scope, enabled: _initiative, foreground: true, busy: false));
      if (!_sameCandidate(latest, candidate)) return;
      _agenda.shown(candidate, now);
      final saved = await _commitArchive();
      if (!saved) {
        _dismissedLocally = true;
        _quarantine();
      }
      admitted = saved && _current(generation) && !_suspended;
      if (_current(generation)) _status = admitted ? '有一条本机建议；不会自动外发' : '主动建议未展示';
    });
    return admitted;
  }

  Future<void> dismissInitiative() async {
    _dismissedLocally = true;
    if (!ready || !_archiveUsable) return;
    await _change('正在暂停主动建议', (generation) async {
      _agenda.dismiss(_now());
      final saved = await _commitArchive();
      if (!saved) _quarantine();
      _dismissedLocally = !saved;
      if (_current(generation)) _status = saved ? '主动建议已暂停' : '本机已暂停；持久状态未确认';
    });
  }

  static bool _sameCandidate(PocketInitiativeCandidate? a, PocketInitiativeCandidate b) =>
      a != null && a.title == b.title && a.text == b.text && a.source == b.source &&
      a.needsConfirmation == b.needsConfirmation &&
      (b.sourceId == null || a.sourceId == b.sourceId) &&
      // Older UI snapshots had no opaque token/sourceId.  Their display
      // fields remain accepted, while all candidates produced by this
      // controller carry a token that prevents cross-controller/epoch reuse.
      (b.controllerToken == null || a.controllerToken == b.controllerToken);

  PocketInitiativeCandidate? _bindInitiativeCandidate(PocketInitiativeCandidate? candidate) {
    if (candidate == null) return null;
    return PocketInitiativeCandidate(
      title: candidate.title,
      text: candidate.text,
      source: candidate.source,
      needsConfirmation: candidate.needsConfirmation,
      sourceId: candidate.sourceId,
      controllerToken: '$_owner:$_storageEpoch:$_revision',
    );
  }

  Future<void> _change(String status, Future<void> Function(int) action, {VoidCallback? onFailure}) async {
    if (_disposed || _changing || _initializing != null) return;
    _changing = true;
    final done = _changeDone = Completer<void>();
    _revokeForegroundGrant();
    _invalidateActive();
    final generation = _generation;
    _status = status;
    _notify();
    try {
      await _writeQueue;
      if (_current(generation)) await action(generation);
    } catch (_) {
      if (_current(generation)) {
        if (onFailure != null) {
          onFailure();
        } else {
          _status = '本机操作未确认';
        }
      }
    } finally {
      _changing = false;
      _changeDone = null;
      if (!done.isCompleted) done.complete();
      _notify();
    }
  }

  Future<bool> _queueWrite(Future<bool> Function() action) {
    _localWrites++;
    final operation = _writeQueue.then((_) => action());
    final guarded = operation.then((value) => value, onError: (Object _, StackTrace _) {
      if (!_disposed) _quarantine();
      return false;
    });
    final finished = guarded.then((value) {
      _localWrites--;
      _notify();
      return value;
    });
    _writeQueue = finished.then<void>((_) {});
    return finished;
  }

  Future<void> _loadArchive(int generation) async {
    _archiveLoaded = false;
    try {
      final loaded = await _bridge.load(_revision);
      if (!_current(generation)) return;
      if (loaded.version < 0) throw const FormatException();
      _decodeArchive(loaded.data);
      _version = loaded.version;
      _archiveLoaded = true;
    } catch (_) {
      if (_current(generation)) _quarantine();
    }
  }

  Future<void> _sealPendingTopic(int generation) async {
    if (!_pendingTopicBoundary || !_archiveUsable || !_current(generation)) return;
    _storageEpoch++;
    _mind.resumeFresh();
    _agenda.clear();
    if (!await _commitArchive()) {
      _quarantine();
      return;
    }
    _pendingTopicBoundary = false;
  }

  String _archiveDocument({PocketTurn? extra}) {
    final rows = <PocketTurn>[..._archive, if (extra != null) extra];
    if (rows.any((turn) => turn.userPhoto != null || turn.assistantSticker != null)) {
      // Photo answers can quote the private pixels. The entire photo exchange,
      // not just its bytes, must stay outside history and portable backup.
      throw const FormatException('temporary photo in archive');
    }
    return jsonEncode(<String, Object?>{
      'schema': rows.any((turn) => turn.userSticker != null || turn.userVoice != null) ? 2 : 1,
      'epoch': _storageEpoch,
      'mind': _mind.exportState(),
      'agenda': _agenda.exportState(),
      'turns': <Object?>[
        for (final turn in rows)
          <String, Object?>{
            'id': turn.id, 'user': turn.user, 'assistant': turn.assistant, 'at': turn.at,
            'epoch': identical(turn, extra) ? _storageEpoch : _epochs[turn.id],
            if (turn.userSticker case final sticker?) 'userSticker': sticker.toJson(),
            if (turn.userVoice case final clip?) 'userVoice': clip.toJson(),
          },
      ],
    });
  }

  Future<bool> _commitArchive({String? document}) async {
    if (!_archiveUsable || _revision.isEmpty || _disposed) return false;
    final revision = _revision;
    final version = _version;
    try {
      final data = document ?? _archiveDocument();
      final next = await _bridge.commit(revision: revision, version: version, data: data);
      if (revision != _revision || version != _version || next != version + 1) return false;
      _version = next;
      _rotateConfirmation();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _decodeArchive(String data) {
    if (data.isEmpty) {
      _forgetArchive();
      _storageEpoch = 0;
      return;
    }
    final record = jsonDecode(data);
    if (record is! Map<String, dynamic> ||
        (record['schema'] != 1 && record['schema'] != 2) ||
        record['epoch'] is! int || record['turns'] is! List || record['mind'] is! Map<String, dynamic> ||
        (record.containsKey('agenda') && record['agenda'] is! Map<String, dynamic>)) {
      throw const FormatException();
    }
    final mindSnapshot = (record['mind'] as Map<String, dynamic>).cast<String, Object?>();
    if (mindSnapshot['schema'] != 1 || mindSnapshot['scope'] != _scope ||
        mindSnapshot['feedback'] is! List<Object?>) {
      throw const FormatException();
    }
    final epoch = record['epoch'] as int;
    if (epoch < 0) throw const FormatException();
    final turns = <PocketTurn>[];
    final epochs = <String, int>{};
    for (final row in record['turns'] as List<Object?>) {
      if (row is! Map<String, dynamic>) throw const FormatException();
      if (row.containsKey('userPhoto') || row.containsKey('assistantSticker')) throw const FormatException();
      final id = row['id'];
      final user = row['user'];
      final assistant = row['assistant'];
      final at = row['at'];
      final turnEpoch = row['epoch'];
      final hasSticker = row.containsKey('userSticker');
      final hasVoice = row.containsKey('userVoice');
      if (id is! String || id.isEmpty || epochs.containsKey(id) ||
          user is! String || user.trim().isEmpty || assistant is! String ||
          (!hasSticker && assistant.trim().isEmpty) ||
          (hasVoice && (record['schema'] != 2 || hasSticker)) ||
          (hasSticker && (record['schema'] != 2 || user != PocketSticker.localLabel || assistant.isNotEmpty)) ||
          at is! int || at < 0 || turnEpoch is! int || turnEpoch < 0 || turnEpoch > epoch) {
        throw const FormatException();
      }
      epochs[id] = turnEpoch;
      turns.add(PocketTurn(
        id: id, user: user, assistant: assistant, at: at,
        userSticker: hasSticker ? PocketSticker.fromJson(row['userSticker']) : null,
        userVoice: hasVoice ? PocketVoiceClip.fromJson(row['userVoice']) : null,
      ));
    }
    _storageEpoch = epoch;
    _archive..clear()..addAll(turns);
    _epochs..clear()..addAll(epochs);
    _rebuildMind(mindSnapshot);
    _agenda.clear();
    final agenda = record['agenda'];
    if (agenda is Map<String, dynamic>) _agenda.restoreState(agenda.cast<String, Object?>());
  }

  void _rebuildMind(Map<String, Object?> snapshot) {
    _mind.setScope(_scope);
    _mind.resumeFresh();
    final valid = <String>{};
    for (final turn in _archive) {
      if (_epochs[turn.id] == _storageEpoch && _isTextTurn(turn)) {
        valid.add(turn.id);
        _mind.onTurnCommitted(turn);
      }
    }
    _mind.restoreState(snapshot, validTurnIds: valid);
  }

  void _applyState(Map<String, Object?> raw) {
    final configured = raw['configured'];
    final provider = raw['provider'];
    final endpoint = raw['endpoint'];
    final model = raw['model'];
    final revision = raw['revision'];
    final history = raw['history'];
    final recall = raw['recall'];
    final initiative = raw['initiative'];
    if (configured is! bool || provider is! String || endpoint is! String ||
        model is! String || revision is! String || history is! bool ||
        recall is! bool || initiative is! bool ||
        (configured && (provider.isEmpty || model.isEmpty || revision.isEmpty || !_safeEndpoint(endpoint)))) {
      throw const PocketBridgeException('invalid_reply');
    }
    _configured = configured;
    _provider = provider;
    _endpoint = endpoint;
    _model = model;
    _revision = revision;
    _history = history && configured;
    _recentContextEpoch++;
    _recall = recall && _history;
    _initiative = initiative && configured;
    if (!_history) _forgetArchive();
  }

  void _forgetArchive() {
    _archiveLoaded = false;
    _archive.clear();
    _epochs.clear();
    _mind.resumeFresh();
    _agenda.clear();
  }

  void _quarantine() {
    _revokeForegroundGrant();
    _quarantined = true;
    _forgetArchive();
  }

  static const _quarantineMessage = '本机历史已隔离；不会读取、外发或覆盖旧档案';
  String _readyStatus() => !_configured
      ? '未配置（离线）'
      : _quarantined ? _quarantineMessage : _needsConfirmation ? '已配置，等待外发确认' : '已就绪';

  void _rotateConfirmation() {
    _confirmationCounter++;
    _lastSavedContextPreview = null;
  }
  void _revokeForegroundGrant() {
    revokeRecentSessionGrant();
    // Transient quote replies are single-request local navigation only. Any
    // authority epoch/revision transition destroys their in-memory link view.
    _discardSentQuoteLinks();
    _needsConfirmation = true;
    _contextApproved = false;
    _rotateConfirmation();
  }
  bool _current(int generation) => !_disposed && generation == _generation;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _invalidateActive() {
    _generation++;
    _cancelModelProbe();
    final id = _activeId;
    _activeId = null;
    if (id != null && _revision.isNotEmpty) {
      unawaited(_bridge.cancel(revision: _revision, id: id).catchError((Object _) {}));
    }
  }

  static bool _safeEndpoint(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty &&
        uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment;
  }

  static final _plainStop = RegExp(
    r'(?:停(?:下|止)|别|不要|不用|不许|不想|拒绝|恢复正常|正常一点|不喜欢|不接受)[^。！？!？\n]{0,16}(?:亲密|暧昧|撒娇|吃醋|调侃|这种语气|这种口吻)',
  );

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _lastSavedContextPreview = null;
    revokeRecentSessionGrant();
    inboxPreferences?.dispose();
    _invalidateActive();
    _forgetArchive();
    _discardTransientTurns();
    super.dispose();
  }
}

class _PocketModelProbe {
  _PocketModelProbe(this.id);
  final String id;
  final Completer<void> cancelled = Completer<void>();
}
