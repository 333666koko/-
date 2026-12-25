import 'dart:async';

import 'package:flutter/material.dart';

/// A small, native-only composer banner for the pocket's private text draft.
///
/// This widget deliberately does not persist anything and never sends text to
/// a callback.  [controller] is observed only to decide whether an unsaved
/// edit exists.  The caller owns the native bridge and revision/route checks;
/// only an explicitly approved restore can modify [controller].
class PocketPrivateDraftBanner extends StatefulWidget {
  const PocketPrivateDraftBanner({
    super.key,
    required this.controller,
    this.onKeepDraft,
    this.savedText,
    this.savedToken,
    this.onRestore,
    this.onDelete,
    this.canRestore,
    this.canDelete,
  });

  static const Key bannerKey = Key('pocket_private_draft_banner');
  static const Key keepKey = Key('pocket_private_draft_keep');
  static const Key restoreKey = Key('pocket_private_draft_restore');
  static const Key deleteKey = Key('pocket_private_draft_delete');

  final TextEditingController controller;

  /// Called only after the user taps “保留草稿”.  It has no text argument;
  /// the caller may read its own controller snapshot and ask the native helper
  /// for explicit confirmation.
  final FutureOr<void> Function()? onKeepDraft;

  /// The locally supplied, already-read retained copy.  It is rendered only
  /// in this banner/dialog surface and is never passed to an action callback.
  final String? savedText;

  /// Opaque compare-and-clear token owned by the caller.  It is intentionally
  /// not rendered and is not passed to [onDelete].
  final String? savedToken;

  /// The caller's no-argument restore closure.  Return true only after
  /// re-checking that the route and revision are still current.  On approval
  /// this widget puts the local [savedText] back into [controller]; the text
  /// never crosses this callback boundary.
  final FutureOr<bool> Function()? onRestore;

  /// The caller's compare-and-clear closure.  It should use the saved token
  /// captured by the caller and never clear a newer draft.
  final FutureOr<void> Function()? onDelete;

  /// Optional current revision/route guard.  It receives no draft text or
  /// token.  A false result disables restore for this frame.
  final bool Function()? canRestore;

  /// Optional guard for deletion, normally used to check the current route
  /// and revision before the caller performs a token CAS.
  final bool Function()? canDelete;

  @override
  State<PocketPrivateDraftBanner> createState() =>
      _PocketPrivateDraftBannerState();
}

class _PocketPrivateDraftBannerState extends State<PocketPrivateDraftBanner> {
  bool _busy = false;
  int _inputEpoch = 0;
  int _savedEpoch = 0;
  late String _observedText;

  TextEditingController get _controller => widget.controller;

  bool get _hasInput => _controller.text.isNotEmpty;

  bool get _hasUnsavedText =>
      _hasInput && (!_hasSavedDraft || _controller.text != widget.savedText);

  bool get _hasSavedDraft =>
      (widget.savedText?.isNotEmpty ?? false) &&
      (widget.savedToken?.isNotEmpty ?? false);

  @override
  void initState() {
    super.initState();
    _observedText = _controller.text;
    _controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant PocketPrivateDraftBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_changed);
      _inputEpoch++;
      _observedText = _controller.text;
      _controller.addListener(_changed);
    }
    if (oldWidget.savedToken != widget.savedToken ||
        oldWidget.savedText != widget.savedText) {
      _savedEpoch++;
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (_observedText == _controller.text) return;
    _observedText = _controller.text;
    _inputEpoch++;
    if (mounted) setState(() {});
  }

  bool _restoreAllowed() {
    // Whitespace is still an edit.  Do not silently replace it.
    if (_controller.text.isNotEmpty) return false;
    return widget.canRestore?.call() ?? true;
  }

  bool _deleteAllowed() => widget.canDelete?.call() ?? true;

  Future<void> _keep() async {
    final callback = widget.onKeepDraft;
    if (_busy || !_hasUnsavedText || callback == null) return;
    setState(() => _busy = true);
    try {
      await callback();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    final callback = widget.onRestore;
    if (_busy || !_hasSavedDraft || callback == null || !_restoreAllowed()) {
      return;
    }
    final text = widget.savedText!;
    final inputEpoch = _inputEpoch;
    final savedEpoch = _savedEpoch;
    final owner = _controller;
    setState(() => _busy = true);
    try {
      // No draft body or token crosses this callback boundary.  The caller's
      // boolean is the final revision/route approval; recheck empty input and
      // the same guard after the await to avoid replacing a newer edit.
      final approved = await callback();
      if (approved &&
          mounted &&
          identical(owner, _controller) &&
          inputEpoch == _inputEpoch &&
          savedEpoch == _savedEpoch &&
          _hasSavedDraft &&
          _restoreAllowed()) {
        owner.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final callback = widget.onDelete;
    if (_busy || !_hasSavedDraft || callback == null || !_deleteAllowed()) {
      return;
    }
    setState(() => _busy = true);
    try {
      await callback();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasUnsaved = _hasUnsavedText;
    final hasSaved = _hasSavedDraft;
    if (!hasUnsaved && !hasSaved) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final restoreEnabled =
        hasSaved &&
        widget.onRestore != null &&
        !_busy &&
        _restoreAllowed();
    final deleteEnabled =
        hasSaved && widget.onDelete != null && !_busy && _deleteAllowed();

    return Card(
      key: PocketPrivateDraftBanner.bannerKey,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasUnsaved)
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Text(
                      '当前输入尚未保留，不会自动保存。',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  TextButton(
                    key: PocketPrivateDraftBanner.keepKey,
                    onPressed: _busy || widget.onKeepDraft == null ? null : _keep,
                    child: const Text('保留草稿'),
                  ),
                ],
              ),
            if (hasSaved) ...[
              if (hasUnsaved) const SizedBox(height: 4),
              Text(
                '已保留一份本机文字草稿。此版本可能来自旧配置模型；恢复后不会自动发送。',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 4),
              SelectionContainer.disabled(
                child: Text(
                  widget.savedText!,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(height: 2),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 4,
                children: [
                  TextButton(
                    key: PocketPrivateDraftBanner.restoreKey,
                    onPressed: restoreEnabled ? _restore : null,
                    child: const Text('恢复已保留草稿'),
                  ),
                  TextButton(
                    key: PocketPrivateDraftBanner.deleteKey,
                    onPressed: deleteEnabled ? _delete : null,
                    child: const Text('删除已保留草稿'),
                  ),
                ],
              ),
              if (_hasInput)
                Text(
                  '当前输入不为空，先清空后才能恢复已保留草稿。',
                  style: theme.textTheme.labelSmall,
                ),
            ],
          ],
        ),
      ),
    );
  }
}
