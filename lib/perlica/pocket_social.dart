import 'package:flutter/material.dart';

import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/screens/customize_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';
import 'package:luna/widgets/luna_page_route.dart';

/// The consent boundary for Pocket's social surfaces.  This deliberately does
/// not remember consent: every post/comment/group send must be visible and
/// cancellable at the point where it would leave the device.
abstract final class PocketSocial {
  static bool owns(CharacterCardDto? card) => PocketRole.owns(card);

  static String _endpoint(ProviderConfigDto config) {
    final uri = Uri.tryParse(config.baseUrl);
    if (uri == null || uri.host.isEmpty) return '无效地址';
    // Never display embedded credentials, query strings or fragments.
    return uri.origin;
  }

  static bool _hasModel(ProviderConfigDto config) =>
      config.hasApiKey && config.primaryModel.trim().isNotEmpty;

  static bool _sameConfig(ProviderConfigDto a, ProviderConfigDto b) =>
      a.protocol == b.protocol && a.baseUrl == b.baseUrl &&
      a.primaryModel == b.primaryModel && a.hasApiKey == b.hasApiKey &&
      a.apiKeyPreview == b.apiKeyPreview && a.contextLength == b.contextLength &&
      a.contextThreshold == b.contextThreshold &&
      a.reasoningEffort == b.reasoningEffort;

  static bool _nativeMatches(CharacterCardDto card, ProviderConfigDto config) {
    try {
      final live = loadPersonaLibrary().cards
          .where((item) => item.id == card.id)
          .firstOrNull;
      return live == card && owns(live) &&
          _sameConfig(loadProviderConfig(cardId: card.id), config);
    } catch (_) {
      return false;
    }
  }

  static bool ready(CharacterCardDto card) =>
      owns(LunaRustBridge.characterCard(card.id)) &&
      _hasModel(LunaRustBridge.textModelFor(card.id).value) &&
      LunaRustBridge.isLiveProviderReadyFor(card.id);

  static bool _foreground(BuildContext context) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return context.mounted &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        ModalRoute.isCurrentOf(context) == true;
  }

  static String disclosure(
    CharacterCardDto card, {
    required String surface,
    required String data,
    required ProviderConfigDto config,
    bool group = false,
  }) {
    final otherServices = group
        ? '\n群内其他角色也可能调用各自模型；已开启的生图或全局语音服务可能处理图片、提示或回复并收费。'
        : '';
    return '小佩社交模型：${config.primaryModel.trim()}（${_endpoint(config)}）。\n'
        '资料范围：$data。\n'
        '用途：$surface。小佩专用私聊和私聊记忆不导入。'
        '费用：供应商可能按账户、请求和用量计费，实际费用未知。'
        '$otherServices';
  }

  static Future<bool> _confirmDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String confirmLabel,
  }) async =>
      await showLunaGlassPopup<bool>(
        context,
        builder: (dialogContext) => LunaGlassDialog(
          title: title,
          confirmLabel: confirmLabel,
          onConfirm: () => Navigator.of(dialogContext).pop(true),
          body: Text(
            message,
            style: TextStyle(
              color: LunaBackdropStyle.glassForegroundOf(dialogContext),
              fontSize: 14.2,
              height: 1.45,
            ),
          ),
        ),
      ) ==
      true;

  static Future<void> _offerSettings(
    BuildContext context,
    CharacterCardDto card,
  ) async {
    if (!_foreground(context)) return;
    final configure = await _confirmDialog(
      context,
      title: '小佩社交模型未配置',
      message: '需要为她单独配置模型、有效地址和 API 密钥。此次邀请不会发送；配置后请重新发起邀请。',
      confirmLabel: '去配置',
    );
    if (configure && _foreground(context) &&
        owns(LunaRustBridge.characterCard(card.id))) {
      await Navigator.of(context).push<void>(
        LunaGlassPageRoute<void>(builder: (_) => CustomizeScreen(cardId: card.id)),
      );
    }
  }

  static Future<bool> confirm(
    BuildContext context,
    CharacterCardDto card, {
    required String surface,
    required String data,
    bool Function()? targetStillValid,
    bool allowUnconfigured = false,
  }) async {
    if (!_foreground(context) || !owns(card) ||
        LunaRustBridge.characterCard(card.id) != card ||
        !(targetStillValid?.call() ?? true)) return false;
    final model = LunaRustBridge.textModelFor(card.id);
    final config = model.value;
    // A member with no social model/key can stay in the group. Rust's group
    // provider skips this card; do not block other members' normal replies.
    if (!ready(card)) {
      if (allowUnconfigured && !_hasModel(config)) {
        return _nativeMatches(card, config);
      }
      if (!allowUnconfigured) await _offerSettings(context, card);
      return false;
    }
    var changed = false;
    void invalidate() => changed = true;
    final library = LunaRustBridge.personaLibrary;
    final lifecycle = AppLifecycleListener(onInactive: invalidate, onPause: invalidate, onDetach: invalidate, onHide: invalidate);
    model.addListener(invalidate);
    library.addListener(invalidate);
    try {
      final accepted = await _confirmDialog(
        context,
        title: '允许小佩社交回复？',
        message: disclosure(
          card,
          surface: surface,
          data: data,
          config: config,
          // Only group call sites allow other configured roles to proceed
          // when Pocket has no credential/model.
          group: allowUnconfigured,
        ),
        confirmLabel: '发送',
      );
      if (!accepted || changed || !_foreground(context) ||
          LunaRustBridge.characterCard(card.id) != card || !_sameConfig(model.value, config) ||
          !ready(card) || !(targetStillValid?.call() ?? true)) return false;
      // Re-read native non-secret metadata immediately before handing off.
      // This cannot provide an atomic Rust lease, but guards stale UI state.
      return _nativeMatches(card, config);
    } finally {
      lifecycle.dispose();
      model.removeListener(invalidate);
      library.removeListener(invalidate);
    }
  }

  static CharacterCardDto? find(Iterable<CharacterCardDto> cards, String id) {
    for (final card in cards) {
      if (card.id == id && owns(card)) return card;
    }
    return null;
  }
}
