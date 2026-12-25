import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, MissingPluginException;

import '../widgets/luna_glass_motion.dart';
import '../widgets/luna_glass_text_editor.dart';
import 'pocket_bridge.dart';

/// A transient native result for explicit preview or deletion. Never put it in
/// an archive, chat request, restoration bucket, diagnostics, or preferences.
final class PocketPrivateDraft {
  const PocketPrivateDraft._(this.text, this.token);

  final String text;
  final String token;
}

enum PocketPrivateDraftFailure { invalidArguments, unavailable, unconfirmed }

final class PocketPrivateDraftException implements Exception {
  const PocketPrivateDraftException(this.failure);

  final PocketPrivateDraftFailure failure;
}

/// Only the three local native operations; no fallback, cache, or retry.
/// Call explicitly from the dedicated foreground chat with its current native
/// revision. Recheck the UI's ownership/epochs after every awaited result.
final class PocketPrivateDraftBridge {
  const PocketPrivateDraftBridge({
    MethodChannel channel = const MethodChannel(PerlicaPocketBridge.channelName),
  }) : _channel = channel;

  static const maxTextCodeUnits = 4096;
  static const _maxTokenCodeUnits = 128;

  final MethodChannel _channel;

  /// Save/clear actions need only the compare-and-swap token. The plaintext
  /// never crosses back into Flutter merely to replace or delete a draft.
  Future<String> privateDraftToken(String revision) async {
    _checkRevision(revision);
    final reply = await _invoke('privateDraftToken', {'revision': revision});
    final token = reply['token'];
    if (reply.length != 1 || token is! String || (token.isNotEmpty && !_validToken(token))) {
      throw _unconfirmed;
    }
    return token;
  }

  /// `null` means a verified empty slot, not an I/O or protocol failure.
  Future<PocketPrivateDraft?> privateDraft(String revision) async {
    _checkRevision(revision);
    final reply = await _invoke('privateDraft', {'revision': revision});
    final text = reply['text'];
    final token = reply['token'];
    if (reply.length != 2 || text is! String || token is! String) {
      throw _unconfirmed;
    }
    if (text.isEmpty && token.isEmpty) return null;
    if (!_validText(text) || !_validToken(token)) throw _unconfirmed;
    return PocketPrivateDraft._(text, token);
  }

  /// Save the exact text for the current, explicitly confirmed action only.
  /// Use the pre-confirmation token, or `''` if the slot was verified empty.
  Future<String> savePrivateDraft({
    required String revision,
    required String text,
    required bool consent,
    required String previousToken,
  }) async {
    _checkRevision(revision);
    if (!consent ||
        !_validText(text) ||
        (previousToken.isNotEmpty && !_validToken(previousToken))) {
      throw _invalidArguments;
    }
    final reply = await _invoke('savePrivateDraft', {
      'revision': revision,
      'text': text,
      'consent': true,
      'previousToken': previousToken,
    });
    final token = reply['token'];
    if (reply.length != 1 ||
        token is! String ||
        !_validToken(token) ||
        token == previousToken) {
      throw _unconfirmed;
    }
    return token;
  }

  /// Compare-and-clear only the pre-confirmation token. `false` means no match
  /// (newer or missing draft), never authority to clear a different token.
  Future<bool> clearPrivateDraft({
    required String revision,
    required String token,
  }) async {
    _checkRevision(revision);
    if (!_validToken(token)) throw _invalidArguments;
    final reply = await _invoke('clearPrivateDraft', {
      'revision': revision,
      'token': token,
    });
    final cleared = reply['cleared'];
    if (reply.length != 1 || cleared is! bool) throw _unconfirmed;
    return cleared;
  }

  Future<Map<Object?, Object?>> _invoke(
    String method,
    Map<String, Object> arguments,
  ) async {
    try {
      final reply = await _channel.invokeMapMethod<Object?, Object?>(
        method,
        arguments,
      );
      if (reply == null) throw _unconfirmed;
      return reply;
    } on MissingPluginException {
      throw const PocketPrivateDraftException(
        PocketPrivateDraftFailure.unavailable,
      );
    } catch (_) {
      // In particular, never carry arbitrary platform error text/details out.
      throw _unconfirmed;
    }
  }

  static const _invalidArguments = PocketPrivateDraftException(
    PocketPrivateDraftFailure.invalidArguments,
  );
  static const _unconfirmed = PocketPrivateDraftException(
    PocketPrivateDraftFailure.unconfirmed,
  );

  static void _checkRevision(String revision) {
    if (revision.trim().isEmpty) throw _invalidArguments;
  }

  static bool _validText(String text) {
    // A well-formed string of at most 4096 UTF-16 units uses at most 12288
    // UTF-8 bytes, already below the native 16 KiB bound.
    if (text.trim().isEmpty || text.length > maxTextCodeUnits) return false;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (_isControl(unit) && unit != 9 && unit != 10 && unit != 13) {
        return false;
      }
      // Reject malformed UTF-16 instead of letting the channel silently
      // substitute replacement characters in the user-confirmed snapshot.
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++i == text.length) return false;
        final low = text.codeUnitAt(i);
        if (low < 0xdc00 || low > 0xdfff) return false;
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        return false;
      }
    }
    return true;
  }

  static bool _validToken(String token) =>
      token.isNotEmpty &&
      token.length <= _maxTokenCodeUnits &&
      token == token.trim() &&
      !token.codeUnits.any(_isControl);

  static bool _isControl(int unit) =>
      unit < 0x20 || (unit >= 0x7f && unit <= 0x9f);
}

abstract final class PocketPrivateDraftDialogKeys {
  static const save = Key('pocket_private_draft_save_confirm');
  static const restore = Key('pocket_private_draft_restore_confirm');
  static const delete = Key('pocket_private_draft_delete_confirm');
  static const preview = Key('pocket_private_draft_preview');
}

/// The dialogs return decisions only. [isCurrent] must compare captured owner,
/// configuration and input epochs, including an edit that was then undone; it
/// should not check whether the owner route is topmost while the dialog is up.
/// The caller must recheck before using the decision and never retry a failure.
Future<bool> showPocketPrivateDraftSaveDialog(
  BuildContext context, {
  required bool Function() isCurrent,
  bool replacing = false,
}) => _confirm(
  context,
  isCurrent: isCurrent,
  title: '保留文字草稿',
  message: replacing
      ? '只在本机加密保留输入框文字，不上传，不保留引用、图片、语音等附件。'
            '本次保留会替换已保留的文字草稿。'
      : '只在本机加密保留输入框文字，不上传，不保留引用、图片、语音等附件。',
  confirmLabel: replacing ? '替换并加密保留' : '加密保留',
  confirmKey: PocketPrivateDraftDialogKeys.save,
);

/// Preview locally; a confirmed decision permits only putting this exact text
/// back in the composer. It does not send, consume or clear the retained copy.
Future<bool> showPocketPrivateDraftRestoreDialog(
  BuildContext context, {
  required PocketPrivateDraft draft,
  required bool hasCurrentEdit,
  required bool Function() isCurrent,
  Listenable? changes,
}) => _confirm(
  context,
  isCurrent: isCurrent,
  title: '恢复已保留草稿',
  message: hasCurrentEdit
      ? '输入框已有编辑。确认后只用下方文字替换当前编辑，不会发送，也不会删除本机已保留的草稿。草稿可能来自更早的模型配置。'
      : '只把下方文字放回输入框，不会发送，也不会删除本机已保留的草稿。草稿可能来自更早的模型配置。',
  confirmLabel: hasCurrentEdit ? '替换输入框文字' : '放回输入框',
  confirmKey: PocketPrivateDraftDialogKeys.restore,
  preview: draft.text,
  changes: changes,
);

/// Keep the exact token read before confirmation and use only it to clear.
Future<bool> showPocketPrivateDraftDeleteDialog(
  BuildContext context, {
  required bool Function() isCurrent,
}) => _confirm(
  context,
  isCurrent: isCurrent,
  title: '删除已保留草稿',
  message: '只删除这份已保留的本机文字草稿，不会清空当前输入框，也不会删除聊天记录。',
  confirmLabel: '删除本机草稿',
  confirmKey: PocketPrivateDraftDialogKeys.delete,
);

Future<bool> _confirm(
  BuildContext context, {
  required bool Function() isCurrent,
  required String title,
  required String message,
  required String confirmLabel,
  required Key confirmKey,
  String? preview,
  Listenable? changes,
}) async {
  if (!context.mounted) return false;
  final owner = ModalRoute.of(context);
  final foreground = ValueNotifier<bool>(true);
  bool current() =>
      context.mounted &&
      foreground.value &&
      _isForeground(WidgetsBinding.instance.lifecycleState) &&
      owner?.isActive != false &&
      identical(owner, ModalRoute.of(context)) &&
      isCurrent();
  bool ownerCurrent() => owner?.isCurrent != false && current();

  AppLifecycleListener? lifecycle;
  var interruptedByRoute = false;
  var confirmingExit = false;
  try {
    if (!ownerCurrent()) return false;
    lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (!_isForeground(state)) foreground.value = false;
      },
    );
    final accepted = await showLunaGlassPopup<bool>(
      context,
      builder: (dialog) => ListenableBuilder(
        listenable: changes == null ? foreground : Listenable.merge([foreground, changes]),
        builder: (dialog, _) {
          // Subscribe to route visibility. Once covered by another route,
          // returning to this popup does not re-authorize its old snapshot.
          final dialogCurrent = ModalRoute.isCurrentOf(dialog) == true;
          if (!dialogCurrent && !confirmingExit) {
            interruptedByRoute = true;
          }
          bool valid() => !interruptedByRoute && current();
          final show = dialogCurrent && valid();
          return LunaGlassDialog(
            title: title,
            confirmLabel: confirmLabel,
            confirmKey: confirmKey,
            onConfirm: !show
                ? null
                : () {
                    if (ModalRoute.of(dialog)?.isCurrent == true) {
                      final accepted = valid();
                      confirmingExit = true;
                      Navigator.of(dialog).pop(accepted);
                    }
                  },
            body: !show
                ? const Text('草稿操作已失效，请取消后重新选择。')
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8,
                    children: [
                      Text(message),
                      if (preview != null)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 176),
                          child: SingleChildScrollView(
                            primary: false,
                            child: SelectionContainer.disabled(
                              child: Text(
                                preview,
                                key: PocketPrivateDraftDialogKeys.preview,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
          );
        },
      ),
    );
    return accepted == true && !interruptedByRoute && ownerCurrent();
  } finally {
    lifecycle?.dispose();
    foreground.dispose();
  }
}

bool _isForeground(AppLifecycleState? state) =>
    state == null || state == AppLifecycleState.resumed;
