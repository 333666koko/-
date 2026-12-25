import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_inbox_preferences.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/screens/customize_screen.dart';
import 'package:luna/screens/voice_model_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_character_avatar.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_surface.dart';

enum PocketRoleRegistration { registering, registered, unavailable }

/// UI dependencies supplied by the Home owner. This holds no credentials or
/// history, creates no controller, and cannot grant any model permissions.
class PocketRoleAccess {
  const PocketRoleAccess({
    required this.controller,
    required this.registration,
    required this.chatRoute,
    required this.currentOwner,
    this.inboxPreferences,
  });

  final PerlicaPocketController controller;
  final ValueListenable<PocketRoleRegistration> registration;
  final Route<void> Function() chatRoute;
  final ValueListenable<PerlicaPocketController?> currentOwner;
  final PocketInboxPreferences? inboxPreferences;

  bool get isCurrent => identical(currentOwner.value, controller);

  PocketChatListEntry get inboxEntry {
    if (!isCurrent) return const PocketChatListEntry();
    return PocketChatListEntry.project(
      isCurrentOwner: true,
      controllerReady: controller.ready && !controller.busy,
      historyEnabled: controller.historyEnabled,
      preferences: inboxPreferences,
      visibleTimestamps: () => controller.turns.map((turn) => turn.at),
    );
  }

  Future<bool> setInboxPinned(bool value) async {
    final preferences = inboxPreferences;
    return isCurrent && preferences != null && await preferences.setPinned(value);
  }

  Future<bool> setInboxActivity(bool value) async {
    final preferences = inboxPreferences;
    return isCurrent && preferences != null && await preferences.setShowActivity(value);
  }

  Widget settingsPage() => PocketOwnerBoundary(
    access: this,
    child: PocketSettings(
      controller: controller,
      voiceRouteGuard: (child) => PocketOwnerBoundary(access: this, child: child),
      isVoiceOwnerCurrent: () => isCurrent,
      voiceOwnerChanges: currentOwner,
    ),
  );

  Widget hubPage({bool fromPrivateChat = false}) => PocketOwnerBoundary(
    access: this,
    child: PocketRoleHub(access: this, fromPrivateChat: fromPrivateChat),
  );

  String get registrationLabel {
    if (PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id))) {
      return '社交角色已登记';
    }
    return registration.value == PocketRoleRegistration.registering
        ? '正在登记社交角色'
        : '社交角色未登记';
  }

  String get privateModelLabel {
    if (!isCurrent) return '专属私聊未启用';
    if (!controller.configured) return '私聊模型未配置或不可用';
    if (!controller.ready) return '私聊模型暂不可用';
    // Local configuration status only; never imply that a provider was
    // contacted, that a connection test passed or that text may be sent.
    return '私聊模型已配置';
  }
}

/// A route may outlive Home's current dependency. Losing or replacing the
/// injected controller must not leave an old private settings/chat page active
/// or silently connect it to the replacement controller.
class PocketOwnerBoundary extends StatelessWidget {
  const PocketOwnerBoundary({super.key, required this.access, required this.child});

  final PocketRoleAccess access;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<PerlicaPocketController?>(
    valueListenable: access.currentOwner,
    child: child,
    builder: (context, owner, child) => identical(owner, access.controller)
        ? child!
        : const PocketPrivateUnavailable(),
  );
}

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push<void>(
    LunaGlassPageRoute<void>(builder: (_) => page),
  );
}

void _pushOwnedCardSettings(
  BuildContext context,
  Widget page, {
  PocketRoleAccess? access,
}) {
  if (access?.isCurrent == false ||
      !PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id))) {
    return;
  }
  _push(context, _ownedCardSettingsBoundary(page, access));
}

Widget _ownedCardSettingsBoundary(Widget page, PocketRoleAccess? access) {
  final guarded = PocketRoleCardBoundary(child: page);
  return access == null ? guarded : PocketOwnerBoundary(access: access, child: guarded);
}

/// All paths into 小佩's settings share the Home-injected Pocket controller.
/// Social configuration is the normal Luna per-card configuration, not the
/// private Pocket provider or personal memory vault.
class PocketRoleHub extends StatefulWidget {
  const PocketRoleHub({super.key, this.access, this.fromPrivateChat = false});

  final PocketRoleAccess? access;

  /// Already on the private chat route; don't stack another copy of it.
  final bool fromPrivateChat;

  static const screenKey = Key('perlica_pocket_role_hub');
  static const privateSettingsKey = Key('perlica_pocket_role_private_settings');
  static const privateChatKey = Key('perlica_pocket_role_private_chat');
  static const pinKey = Key('perlica_pocket_role_inbox_pin');
  static const activityKey = Key('perlica_pocket_role_inbox_activity');
  static const displayReloadKey = Key('perlica_pocket_role_inbox_reload');
  static const socialModelKey = Key('perlica_pocket_role_social_model');
  static const publicProfileKey = Key('perlica_pocket_role_public_profile');
  static const voiceSettingsKey = Key('perlica_pocket_role_voice_settings');

  @override
  State<PocketRoleHub> createState() => _PocketRoleHubState();
}

class _PocketRoleHubState extends State<PocketRoleHub> {
  final _scroll = ScrollController();

  Future<void> _setInboxDisplay(
    PocketRoleAccess access,
    bool value, {
    required bool pin,
  }) async {
    if (!mounted || !access.isCurrent ||
        !identical(access.controller, widget.access?.controller) ||
        !identical(access.inboxPreferences, widget.access?.inboxPreferences)) {
      return;
    }
    final saved = await (pin ? access.setInboxPinned(value) : access.setInboxActivity(value));
    if (mounted && access.isCurrent && !saved &&
        identical(access.controller, widget.access?.controller)) {
      showLunaToast(context, '本机显示设置更新未确认，请重新读取。', isError: true);
    }
  }

  List<Widget> _inboxDisplaySection(BuildContext context, PocketRoleAccess access,
      PocketInboxPreferences preferences) => [
    const SizedBox(height: 16),
    _sectionText(context, '消息列表 · 仅本机'),
    LunaSurface(
      borderRadius: prism.AppCorner.xl,
      child: Column(
        children: [
          LunaSettingsRow(
            icon: (ink) => LunaGlyph.pin(size: 20, color: ink),
            title: '置顶聊天',
            showChevron: false,
            onTap: null,
            trailing: LunaPrismSwitch(
              key: PocketRoleHub.pinKey,
              semanticLabel: '小佩本机置顶聊天',
              value: preferences.pinned,
              onChanged: preferences.canChangePin
                  ? (value) => unawaited(_setInboxDisplay(access, value, pin: true))
                  : null,
            ),
          ),
          const LunaGlassCardDivider(indent: 52),
          LunaSettingsRow(
            icon: (ink) => LunaGlyph.bubble(color: ink),
            title: '在消息列表显示活动时间',
            wrapTitle: true,
            showChevron: false,
            onTap: null,
            trailing: LunaPrismSwitch(
              key: PocketRoleHub.activityKey,
              semanticLabel: '小佩本机活动时间',
              value: preferences.showActivity,
              onChanged: preferences.canChange && !preferences.activityDisableUnconfirmed
                  ? (value) => unawaited(_setInboxDisplay(access, value, pin: false))
                  : null,
            ),
          ),
          if (!preferences.ready && !preferences.busy) ...[
            const LunaGlassCardDivider(indent: 52),
            LunaSettingsRow(
              rowKey: PocketRoleHub.displayReloadKey,
              leading: const SizedBox.shrink(),
              title: '显示设置暂不可用，重新读取',
              wrapTitle: true,
              onTap: () {
                if (access.isCurrent) unawaited(preferences.initialize());
              },
            ),
          ],
          if (preferences.activityDisableUnconfirmed) ...[
            const LunaGlassCardDivider(indent: 52),
            LunaSettingsRow(
              leading: const SizedBox.shrink(),
              title: '活动时间已隐藏，再次确认关闭',
              wrapTitle: true,
              onTap: preferences.canChange
                  ? () => unawaited(_setInboxDisplay(access, false, pin: false))
                  : null,
            ),
          ],
        ],
      ),
    ),
    _explanation(context, '置顶仅调整此设备的私聊入口。活动时间默认隐藏；开启本机历史并在这里另行开启后，仅显示当前可见私聊的最新时间，不显示聊天正文，也不保存活动时间。'),
  ];

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dependency = widget.access;
    return ListenableBuilder(
      listenable: Listenable.merge([
        LunaRustBridge.personaLibrary,
        if (dependency != null) ...[
          dependency.controller,
          dependency.registration,
          dependency.currentOwner,
          if (dependency.inboxPreferences case final preferences?) preferences,
        ],
      ]),
      builder: (context, _) {
        final access = dependency?.isCurrent == true ? dependency : null;
        final card = LunaRustBridge.characterCard(PocketRole.id);
        final registered = PocketRole.owns(card);
        return LunaSettingsPage(
          screenKey: PocketRoleHub.screenKey,
          controller: _scroll,
          adaptiveGlass: true,
          header: LunaGlassPageHeader(
            title: '小佩设置',
            onBack: () => Navigator.maybePop(context),
          ),
          buildChildren: (context) => [
            if (registered && card != null) ...[
              LunaSurface(
                borderRadius: prism.AppCorner.xl,
                child: LunaSettingsRow(
                  leading: LunaCharacterAvatar(
                    cardId: card.id,
                    displayName: card.displayName,
                    avatarPath: card.avatarPath,
                    size: 40,
                  ),
                  title: card.displayName,
                  subtitle: 'Luna 原生社交角色',
                  showChevron: false,
                  onTap: null,
                ),
              ),
              const SizedBox(height: 16),
            ],
            _sectionText(context, '私聊 · 专属 Pocket'),
            LunaSurface(
              borderRadius: prism.AppCorner.xl,
              child: Column(
                children: [
                  LunaSettingsRow(
                    rowKey: PocketRoleHub.privateSettingsKey,
                    icon: (ink) => LunaGlyph.customize(size: 20, color: ink),
                    title: '私聊文本模型与历史授权',
                    subtitle: access?.privateModelLabel ?? '专属私聊未启用',
                    showChevron: access != null,
                    onTap: access == null
                        ? null
                        : () => _push(
                            context,
                            access.settingsPage(),
                          ),
                  ),
                  if (!widget.fromPrivateChat) ...[
                    const LunaGlassCardDivider(indent: 52),
                    LunaSettingsRow(
                      rowKey: PocketRoleHub.privateChatKey,
                      icon: (ink) => LunaGlyph.bubble(color: ink),
                      title: '打开专属私聊',
                      showChevron: access != null,
                      onTap: access == null
                          ? null
                          : () => Navigator.of(context).push<void>(access.chatRoute()),
                    ),
                  ],
                ],
              ),
            ),
            _explanation(context, '私聊走单独的 Pocket API。保存、回忆与外发的授权仅在此范围内有效，和其他角色、群聊、朋友圈的记录分开。'),
            const SizedBox(height: 16),
            _sectionText(context, '社交 · Luna 角色卡'),
            LunaSurface(
              borderRadius: prism.AppCorner.xl,
              child: registered
                  ? Column(
                      children: [
                        PocketSocialModelRow(
                          rowKey: PocketRoleHub.socialModelKey,
                          access: dependency,
                        ),
                        const LunaGlassCardDivider(indent: 52),
                        const PocketPublicProfileRow(
                          rowKey: PocketRoleHub.publicProfileKey,
                        ),
                      ],
                    )
                  : LunaSettingsRow(
                      leading: const SizedBox.shrink(),
                      title: access?.registration.value == PocketRoleRegistration.registering
                          ? '正在登记社交角色'
                          : '社交角色未登记',
                      subtitle: '不影响专属私聊',
                      showChevron: false,
                      onTap: null,
                    ),
            ),
            _explanation(context, '群聊和朋友圈使用 Luna 角色卡的文本与生图模型，不使用私聊 API 密钥或私人记忆。'),
            const SizedBox(height: 16),
            _sectionText(context, '语音 · 共享 Luna 全局设置'),
            LunaSurface(
              borderRadius: prism.AppCorner.xl,
              child: LunaSettingsRow(
                rowKey: PocketRoleHub.voiceSettingsKey,
                icon: (ink) => LunaGlyph.voiceWave(size: 20, color: ink),
                title: '全局语音模型',
                subtitle: registered
                    ? '共享语音服务 · 小佩音色'
                    : '小佩角色未登记，无法设置音色',
                showChevron: registered,
                onTap: registered
                    ? () => _pushOwnedCardSettings(
                        context,
                         VoiceModelScreen(
                           cardId: PocketRole.id,
                           confirmNetworkActions: true,
                           isNetworkOwnerCurrent: () => (dependency?.isCurrent ?? true) &&
                               PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id)),
                           networkOwnerChanges: Listenable.merge([
                             dependency?.currentOwner, LunaRustBridge.personaLibrary,
                           ]),
                         ),
                        access: dependency,
                      )
                    : null,
              ),
            ),
            _explanation(
              context,
              '语音服务配置对 Luna 全局生效，音色和语速只针对已登记的小佩角色。这里不配置 Pocket 私聊文本或历史。',
            ),
            if (access != null && access.inboxPreferences != null)
              ..._inboxDisplaySection(context, access, access.inboxPreferences!),
          ],
        );
      },
    );
  }
}

Widget _sectionText(BuildContext context, String title) => Padding(
  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
  child: Text(
    title,
    style: TextStyle(
      color: LunaBackdropStyle.glassForegroundOf(context),
      fontSize: 15,
      fontWeight: FontWeight.w600,
    ),
  ),
);

Widget _explanation(BuildContext context, String text) => Padding(
  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
  child: Text(text, style: TextStyle(
    color: LunaBackdropStyle.glassForegroundOf(context).withValues(alpha: .72),
    fontSize: 13,
    height: 1.45,
  )),
);

/// Used by the hub and by group-member role settings. The current card is
/// verified again on tap; a name or the reserved ID alone is not ownership.
class PocketSocialModelRow extends StatelessWidget {
  const PocketSocialModelRow({super.key, this.rowKey, this.access});

  final Key? rowKey;
  final PocketRoleAccess? access;

  @override
  Widget build(BuildContext context) {
    if (!PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id))) {
      return const SizedBox.shrink();
    }
    return ValueListenableBuilder<ProviderConfigDto>(
      valueListenable: LunaRustBridge.textModelFor(PocketRole.id),
      builder: (context, cfg, _) => LunaSettingsRow(
        rowKey: rowKey,
        icon: (ink) => LunaGlyph.customize(size: 20, color: ink),
        title: '社交模型',
        subtitle: '群聊、朋友圈的文本与生图',
        wrapValue: true,
        trailingText: cfg.primaryModel.trim().isEmpty ? '未配置' : cfg.primaryModel,
        onTap: () => _pushOwnedCardSettings(
          context,
           CustomizeScreen(cardId: PocketRole.id,
             routeGuard: (child) => _ownedCardSettingsBoundary(child, access)),
          access: access,
        ),
      ),
    );
  }
}

class PocketPublicProfileRow extends StatelessWidget {
  const PocketPublicProfileRow({super.key, this.rowKey});

  final Key? rowKey;

  @override
  Widget build(BuildContext context) => LunaSettingsRow(
    rowKey: rowKey,
    icon: (ink) => LunaGlyph.persona(size: 20, color: ink),
    title: '社交角色档案',
    subtitle: '查看公开人设（不含私聊记忆）',
    onTap: () {
      if (PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id))) {
        _push(context, const PocketPublicProfile());
      }
    },
  );
}

/// The owned native card is the registration; the reserved ID by itself is
/// not proof. Re-check the live library even after a settings route is pushed.
class PocketRoleCardBoundary extends StatelessWidget {
  const PocketRoleCardBoundary({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<PersonaLibraryDto>(
    valueListenable: LunaRustBridge.personaLibrary,
    child: child,
    builder: (context, _, child) {
      if (PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id))) {
        return child!;
      }
      return const PocketRoleSettingsUnavailable();
    },
  );
}

class PocketRoleSettingsUnavailable extends StatefulWidget {
  const PocketRoleSettingsUnavailable({super.key});

  static const screenKey = Key('perlica_pocket_role_settings_unavailable');

  @override
  State<PocketRoleSettingsUnavailable> createState() =>
      _PocketRoleSettingsUnavailableState();
}

class _PocketRoleSettingsUnavailableState
    extends State<PocketRoleSettingsUnavailable> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LunaSettingsPage(
    screenKey: PocketRoleSettingsUnavailable.screenKey,
    controller: _scroll,
    adaptiveGlass: true,
    header: LunaGlassPageHeader(
      title: '小佩设置',
      onBack: () => Navigator.maybePop(context),
    ),
    buildChildren: (context) => [
      _explanation(context, '社交角色已移除或被其他卡片占用，不能继续编辑小佩的社交或语音设置。'),
    ],
  );
}

/// The reserved card is owned by registration, not an editable user card.
/// Never display or edit its machine marker, ID, default status or private
/// Pocket data as part of this public profile.
class PocketPublicProfile extends StatefulWidget {
  const PocketPublicProfile({super.key});

  static const screenKey = Key('perlica_pocket_public_profile');

  @override
  State<PocketPublicProfile> createState() => _PocketPublicProfileState();
}

class _PocketPublicProfileState extends State<PocketPublicProfile> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<PersonaLibraryDto>(
    valueListenable: LunaRustBridge.personaLibrary,
    builder: (context, _, _) {
      final card = LunaRustBridge.characterCard(PocketRole.id);
      return LunaSettingsPage(
        screenKey: PocketPublicProfile.screenKey,
        controller: _scroll,
        adaptiveGlass: true,
        header: LunaGlassPageHeader(
          title: '社交角色档案',
          onBack: () => Navigator.maybePop(context),
        ),
        buildChildren: (context) {
          if (!PocketRole.owns(card) || card == null) {
            return [_explanation(context, '社交角色未登记，暂无档案。')];
          }
          return [
            LunaSurface(
              borderRadius: prism.AppCorner.xl,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LunaSettingsRow(
                    leading: LunaCharacterAvatar(
                      cardId: card.id,
                      displayName: card.displayName,
                      avatarPath: card.avatarPath,
                    ),
                    title: card.displayName,
                    showChevron: false,
                    onTap: null,
                  ),
                  const LunaGlassCardDivider(),
                  _sectionText(context, '角色简介'),
                  _explanation(context, card.description),
                  const SizedBox(height: 16),
                  _sectionText(context, '公开人设'),
                  _explanation(context, PocketRole.publicSetting(card)),
                  const SizedBox(height: 16),
                ],
              ),
            ),
            _explanation(context, '这是随应用登记的社交角色档案，仅供查看，不是私聊认知或记忆档案。'),
          ];
        },
      );
    },
  );
}

/// Previously persisted owned card opened in a build with no Pocket owner.
/// Fail closed rather than putting the same identity on a normal DM engine.
class PocketPrivateUnavailable extends StatefulWidget {
  const PocketPrivateUnavailable({super.key});

  static const screenKey = Key('perlica_pocket_private_unavailable');

  @override
  State<PocketPrivateUnavailable> createState() => _PocketPrivateUnavailableState();
}

class _PocketPrivateUnavailableState extends State<PocketPrivateUnavailable> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LunaSettingsPage(
    screenKey: PocketPrivateUnavailable.screenKey,
    controller: _scroll,
    adaptiveGlass: true,
    header: LunaGlassPageHeader(title: '小佩', onBack: () => Navigator.maybePop(context)),
    buildChildren: (context) => [
      _explanation(context, '当前版本未启用小佩专属私聊。不会使用社交模型或普通角色会话代替。'),
    ],
  );
}
