import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/screens/luna_group_chat_screen.dart';
import 'package:luna/screens/luna_group_editor_screen.dart';
import 'package:luna/screens/moments_screen.dart';
import 'package:luna/screens/persona_screen.dart';
import 'package:luna/screens/settings_screen.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/perlica/sync_entry.dart';
import 'package:luna/services/luna_background_bridge.dart';
import 'package:luna/services/luna_diagnostics.dart';
import 'package:luna/services/luna_group_chats.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_user_profile.dart';
import 'package:luna/services/luna_sticker_library.dart';
import 'package:luna/services/rust_bridge/luna_group_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/api/stickers.dart';
import 'package:luna/theme/luna_monet.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_surface.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_floating_navigation_dock.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_shared_stickers.dart';
import 'package:luna/widgets/luna_wallpaper_availability.dart';

import 'luna_chat_engine.dart';
import 'luna_chat_screen.dart';

/// Root 3-tab shell hosting:
/// - Tab 0 (`Luna`): WeChat-style character message list
/// - Tab 1 (`朋友圈`): Local Moments timeline
/// - Tab 2 (`我`): Global settings & management hub
/// Floating above all tabs is [LunaFloatingNavigationDock].
class LunaHomePage extends StatefulWidget {
  const LunaHomePage({
    super.key,
    this.chatCompletion,
    this.onResume,
    this.perlicaSyncOwner,
    this.perlicaPocket,
  });

  @visibleForTesting
  final LunaChatCompletion? chatCompletion;
  final VoidCallback? onResume;

  /// Explicit trusted owner for the isolated R1 Perlica route. Null preserves
  /// the existing temporary-bridge behavior exactly.
  final PerlicaSyncEntryOwner? perlicaSyncOwner;

  /// Optional mobile-first Pocket companion. A non-null value is used only
  /// when [perlicaSyncOwner] is absent; the trusted sync route always wins.
  final PerlicaPocketController? perlicaPocket;

  static const Key tabLunaKey = Key('luna_tab_luna');
  static const Key tabMomentsKey = Key('luna_tab_moments');
  static const Key tabMeKey = Key('luna_tab_me');

  @override
  State<LunaHomePage> createState() => _LunaHomePageState();
}

class _LunaHomePageState extends State<LunaHomePage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const int _tabCount = 3;
  static const Duration _tabFadeInDuration = prism.fadeTabDuration;
  static const Duration _tabFadeOutDuration = Duration(milliseconds: 160);

  late final LunaChatEngine _engine;
  late final LunaGroupChats _groups;
  late final List<AnimationController> _tabOpacities;
  int _selectedTab = 0;
  bool _creatingRole = false;
  bool _navigatingGroup = false;
  ({String id, LunaGlassPageRoute<void> route})? _activeGroupRoute;
  int _groupLinkGeneration = 0;
  bool _showingShare = false;
  LunaGlassPageRoute<void>? _activePerlicaRoute;
  PerlicaSyncEntryOwner? _activePerlicaOwner;
  int? _activePerlicaOwnerRevision;
  int _perlicaRouteEpoch = 0;
  late final Future<void> _profileReady;
  final _pocketRegistrationStatus = ValueNotifier<PocketRoleRegistration>(
    PocketRoleRegistration.registering,
  );
  final _currentPocketOwner = ValueNotifier<PerlicaPocketController?>(null);
  Future<void>? _pocketRegistration;

  PerlicaPocketController? get _pocketController =>
      widget.perlicaSyncOwner == null ? widget.perlicaPocket : null;

  PocketRoleAccess? get _pocketAccess {
    final pocket = _pocketController;
    return pocket == null
        ? null
        : PocketRoleAccess(
            controller: pocket,
            registration: _pocketRegistrationStatus,
            currentOwner: _currentPocketOwner,
            inboxPreferences: pocket.inboxPreferences,
            chatRoute: () => mounted && identical(_pocketController, pocket)
                ? _perlicaChatRoute()
                : LunaGlassPageRoute<void>(builder: (_) => const PocketPrivateUnavailable()),
          );
  }

  bool get _android => !kIsWeb && Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.perlicaSyncOwner?.addListener(_handlePerlicaOwnerChanged);
    _engine = LunaChatEngine(
      chatCompletion: widget.chatCompletion,
      onToast: (message, {bool isError = false}) {
        if (mounted) showLunaToast(context, message, isError: isError);
      },
    );
    _groups = _engine.groupChats;
    _currentPocketOwner.value = _pocketController;
    // In the actual App this Home is mounted only when StartupAgreement has
    // entered. The local registry neither selects a new active card nor makes
    // a provider request. Keep the dedicated route usable if it cannot commit.
    if (_pocketController != null) {
      _pocketRegistration = _registerPocketRole();
    }
    _profileReady = LunaUserProfile.load();
    runLunaDetached(_profileReady, LunaEvent.storageFailed);
    LunaBackgroundBridge.ensureHandlerRegistered();
    LunaBackgroundBridge.onNotificationDeepLink = _handleNotificationDeepLink;
    LunaBackgroundBridge.onGroupNotificationDeepLink = _consumeGroupDeepLink;
    LunaBackgroundBridge.onGroupProactiveUpdated =
        _engine.handleNativeGroupProactiveUpdated;
    LunaBackgroundBridge.onDetachedJobUpdated =
        _engine.handleNativeDetachedJobUpdated;
    unawaited(_consumeInitialDeepLink());
    _consumeGroupDeepLink();
    _tabOpacities = List<AnimationController>.generate(
      _tabCount,
      (int i) => AnimationController(
        vsync: this,
        value: i == _selectedTab ? 1.0 : 0.0,
        duration: _tabFadeInDuration,
        reverseDuration: _tabFadeOutDuration,
      ),
      growable: false,
    );
    if (_android) {
      LunaSharedStickers.listen(_scheduleSharedStickers);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scheduleSharedStickers();
        runLunaDetached(_resumeStickerTagging(), LunaEvent.storageFailed);
        runLunaDetached(_refreshGroups(), LunaEvent.storageFailed);
      });
    }
  }

  Future<void> _registerPocketRole() async {
    _pocketRegistrationStatus.value = PocketRoleRegistration.registering;
    var registered = false;
    try {
      // The parent StartupAgreement mounts this widget only after consent
      // has been read or durably committed. Do not re-read that vault record.
      registered = await PocketRole.ensureRegistered();
    } catch (_) {
      // Failed role registration must not break Home or block the independent
      // Pocket controller/configuration. No retry on an unknown outcome.
    }
    if (!mounted) return;
    _pocketRegistrationStatus.value = registered
        ? PocketRoleRegistration.registered
        : PocketRoleRegistration.unavailable;
  }

  Future<void> _resumeStickerTagging() async {
    await LunaRustBridge.ensureInitialized();
    if (LunaRustBridge.hasMemoryStorage) await scheduleAiStickerTagging();
  }

  void _scheduleSharedStickers() {
    if (mounted && !_showingShare) {
      runLunaDetached(_showSharedStickers(), LunaEvent.storageFailed);
    }
  }

  Future<void> _showSharedStickers() async {
    _showingShare = true;
    try {
      while (mounted &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        final id = await LunaSharedStickers.pending();
        if (!mounted ||
            id == null ||
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed) {
          return;
        }
        final appearance = LunaRustBridge.appearanceConfig.value;
        final resolved = LunaThemeScope.of(context);
        final chat = _engine.openCardId != null || _groups.hasOpenGroup;
        await LunaSharedStickers.showDestination(
          context,
          id: id,
          canvas: chat
              ? resolved.chatBackgroundColor
              : resolved.homeBackgroundColor,
          wallpaper: chat
              ? appearance.chatBgImagePath
              : appearance.settingsBgImagePath,
        );
      }
    } finally {
      _showingShare = false;
    }
  }

  @override
  void dispose() {
    widget.perlicaSyncOwner?.removeListener(_handlePerlicaOwnerChanged);
    _activePerlicaOwner?.session.disconnect();
    _activePerlicaRoute = null;
    _pocketRegistrationStatus.dispose();
    _currentPocketOwner.dispose();
    if (_android) LunaSharedStickers.listen(null);
    if (identical(
      LunaBackgroundBridge.onNotificationDeepLink,
      _handleNotificationDeepLink,
    )) {
      LunaBackgroundBridge.onNotificationDeepLink = null;
    }
    if (LunaBackgroundBridge.onGroupNotificationDeepLink ==
        _consumeGroupDeepLink) {
      LunaBackgroundBridge.onGroupNotificationDeepLink = null;
    }
    if (LunaBackgroundBridge.onGroupProactiveUpdated ==
        _engine.handleNativeGroupProactiveUpdated) {
      LunaBackgroundBridge.onGroupProactiveUpdated = null;
    }
    if (identical(
      LunaBackgroundBridge.onDetachedJobUpdated,
      _engine.handleNativeDetachedJobUpdated,
    )) {
      LunaBackgroundBridge.onDetachedJobUpdated = null;
    }
    WidgetsBinding.instance.removeObserver(this);
    for (final AnimationController controller in _tabOpacities) {
      controller.dispose();
    }
    _engine.dispose();
    super.dispose();
  }

  Future<void> _consumeInitialDeepLink() async {
    final String? cardId = await LunaBackgroundBridge.consumeInitialDeepLink();
    if (!mounted || cardId == null) return;
    await _handleNotificationDeepLink(cardId);
  }

  Future<void> _handleNotificationDeepLink(String cardId) async {
    final request = ++_groupLinkGeneration;
    if (cardId == PocketRole.id) {
      await _pocketRegistration;
      await LunaRustBridge.ensureInitialized();
      if (!mounted || request != _groupLinkGeneration) return;
      if (PocketRole.owns(LunaRustBridge.characterCard(cardId))) {
        // Never open/clear or hydrate the ordinary private conversation for
        // this identity. A notification can only bring up Pocket (or a local
        // disabled screen when the current build has no Pocket controller).
        unawaited(LunaBackgroundBridge.clearRoleNotification(cardId));
        _selectTab(0);
        final nav = Navigator.of(context);
        final active = _activePerlicaRoute;
        if (_pocketController != null && active != null) {
          if (active.isActive) {
            nav.popUntil((route) => route == active || route.isFirst);
            return;
          }
          await active.completed;
          if (!mounted || request != _groupLinkGeneration) return;
        }
        nav.popUntil((route) => route.isFirst);
        _openRoleChat(cardId);
        return;
      }
    }
    await _engine.waitForHistoryReady();
    if (!mounted) return;
    if (LunaRustBridge.characterCard(cardId) == null) {
      await LunaRustBridge.ensureInitialized();
      if (!mounted || LunaRustBridge.characterCard(cardId) == null) return;
    }
    await _engine.syncBackgroundInbox();
    if (!mounted) return;
    unawaited(LunaBackgroundBridge.clearRoleNotification(cardId));
    if (_engine.openCardId == cardId) {
      unawaited(LunaBackgroundBridge.setActiveForegroundRole(cardId));
      return;
    }
    if (_selectedTab != 0) {
      _selectTab(0);
    }
    final NavigatorState? nav = Navigator.maybeOf(context);
    if (nav != null && nav.canPop()) {
      nav.popUntil((Route<dynamic> route) => route.isFirst);
    }
    if (mounted) {
      _openRoleChat(cardId);
    }
  }

  void _consumeGroupDeepLink() {
    runLunaDetached(_handleGroupDeepLink(), LunaEvent.backgroundFailed);
  }

  Future<void> _handleGroupDeepLink() async {
    final id = await LunaBackgroundBridge.consumeGroupDeepLink();
    if (!mounted || id == null) return;
    final request = ++_groupLinkGeneration;
    bool current() => mounted && request == _groupLinkGeneration;
    await _engine.syncBackgroundInbox();
    if (!current()) return;
    final known = _groups.detailsFor(id);
    final details = known ?? await LunaGroupBridge.findDetails(id);
    if (!mounted || details == null || request != _groupLinkGeneration) return;

    _selectTab(0);
    final nav = Navigator.of(context);
    final active = _activeGroupRoute;
    if (active != null && active.id == id && active.route.isActive) {
      nav.popUntil((route) => route == active.route || route.isFirst);
      return;
    }
    nav.popUntil((route) => route.isFirst);
    if (active != null) await active.route.completed;
    if (current()) await _showGroup(details);
  }

  @override
  void didHaveMemoryPressure() {
    _engine.handleMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _engine.handleLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      widget.onResume?.call();
      if (_android) {
        _scheduleSharedStickers();
        runLunaDetached(_refreshGroups(), LunaEvent.storageFailed);
        if (_selectedTab == 2) {
          runLunaDetached(
            LunaStickerLibrary.ai.load(),
            LunaEvent.storageFailed,
          );
        }
      }
    }
  }

  void _selectTab(int nextIndex) {
    if (nextIndex == _selectedTab || nextIndex < 0 || nextIndex >= _tabCount) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final bool disable = MediaQuery.disableAnimationsOf(context);
    setState(() => _selectedTab = nextIndex);
    if (nextIndex == 2) {
      runLunaDetached(LunaStickerLibrary.ai.load(), LunaEvent.storageFailed);
    }
    for (int i = 0; i < _tabCount; i++) {
      final AnimationController ctrl = _tabOpacities[i];
      if (disable) {
        ctrl.value = i == nextIndex ? 1.0 : 0.0;
      } else if (i == nextIndex) {
        ctrl.animateTo(1.0, curve: prism.Easing.standardDecelerate);
      } else {
        ctrl.animateBack(0.0, curve: Curves.easeOut);
      }
    }
  }

  void _openRoleChat(String cardId) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (PocketRole.owns(LunaRustBridge.characterCard(cardId)) &&
        _pocketController != null) {
      _openPerlica();
      return;
    }
    Navigator.of(context).push<void>(_roleChatRoute(cardId));
  }

  void _openPerlica() {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_activePerlicaRoute != null) return;
    unawaited(Navigator.of(context).push<void>(_perlicaChatRoute()));
  }

  LunaGlassPageRoute<void> _perlicaChatRoute() {
    final owner = widget.perlicaSyncOwner;
    final routeEpoch = ++_perlicaRouteEpoch;
    final pocket = _pocketController;
    final access = _pocketAccess;
    final route = LunaGlassPageRoute<void>(
      builder: (_) => pocket != null && access != null
          ? PocketOwnerBoundary(
              access: access,
              child: PocketChat(
                controller: pocket,
                settingsPageBuilder: () => access.hubPage(fromPrivateChat: true),
              ),
            )
          : owner != null && !owner.mayOpenRoute
          ? Scaffold(
              key: PerlicaScreen.screenKey,
              appBar: AppBar(title: const Text('小佩 · 专用会话')),
              body: Center(child: Text(owner.lastError != null
                  ? '本机撤权结果未明；旧会话已封闭。'
                  : owner.closed ? '专用会话已关闭。'
                  : owner.clearConfirmed ? '小佩专用会话已撤权，页面正文已清除。'
                  : '专用会话已封闭；本机清除结果需核对。')),
            )
          : PerlicaScreen(syncSession: owner?.session),
    );
    _activePerlicaRoute = route;
    _activePerlicaOwner = owner;
    _activePerlicaOwnerRevision = owner?.revision;
    // Also tracks routes pushed by group members or the settings hub.
    unawaited(route.completed.whenComplete(() {
      if (routeEpoch == _perlicaRouteEpoch && identical(_activePerlicaRoute, route)) {
        _activePerlicaRoute = null;
        _activePerlicaOwner = null;
        _activePerlicaOwnerRevision = null;
      }
    }));
    return route;
  }

  void _handlePerlicaOwnerChanged() {
    _schedulePerlicaRouteRemoval();
  }

  void _schedulePerlicaRouteRemoval() {
    if (!mounted) return;
    final route = _activePerlicaRoute;
    if (route == null || !route.isActive) return;
    final observedEpoch = _perlicaRouteEpoch;
    final routeOwner = _activePerlicaOwner;
    final routeRevision = _activePerlicaOwnerRevision;
    routeOwner?.session.disconnect();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || observedEpoch != _perlicaRouteEpoch ||
          !identical(route, _activePerlicaRoute) || !route.isActive ||
          !identical(routeOwner, _activePerlicaOwner) ||
          routeRevision != _activePerlicaOwnerRevision) {
        return;
      }
      // Remove exactly the owned route. Do not pop a dialog/route pushed above
      // it (or a role/group route) just because the owner changed.
      route.navigator?.removeRoute(route);
      if (identical(_activePerlicaRoute, route)) {
        _activePerlicaRoute = null;
        _activePerlicaOwner = null;
        _activePerlicaOwnerRevision = null;
      }
      _perlicaRouteEpoch++;
    });
    // addPostFrameCallback alone does not request another frame when invoked
    // from didUpdateWidget. Ensure the deferred route mutation is scheduled.
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didUpdateWidget(covariant LunaHomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldPocket = oldWidget.perlicaSyncOwner == null
        ? oldWidget.perlicaPocket
        : null;
    if (!identical(oldPocket, _pocketController)) {
      // Revoke permissions and cancel any active request synchronously. Only
      // the listener notification is deferred so an already-mounted settings
      // route cannot briefly continue using the old owner during this build.
      if (oldPocket != null) {
        unawaited(oldPocket.stop(deferNotification: true));
      }
      // Settings pages are separate Navigator routes. Notify the owner fence
      // after this build to avoid marking a sibling route dirty mid-build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _currentPocketOwner.value = _pocketController;
      });
      _schedulePerlicaRouteRemoval();
    }
    if (oldPocket == null && _pocketController != null) {
      _pocketRegistration ??= _registerPocketRole();
    }
    if (!identical(oldWidget.perlicaSyncOwner, widget.perlicaSyncOwner)) {
      oldWidget.perlicaSyncOwner?.removeListener(_handlePerlicaOwnerChanged);
      widget.perlicaSyncOwner?.addListener(_handlePerlicaOwnerChanged);
      final route = _activePerlicaRoute;
      if (route != null && route.isActive) {
        _schedulePerlicaRouteRemoval();
      }
    }
  }

  LunaGlassPageRoute<void> _roleChatRoute(String cardId) {
    if (PocketRole.owns(LunaRustBridge.characterCard(cardId))) {
      return _pocketController == null
          ? LunaGlassPageRoute<void>(builder: (_) => const PocketPrivateUnavailable())
          : _perlicaChatRoute();
    }
    unawaited(_engine.enterRoleChat(cardId));
    return LunaGlassPageRoute<void>(
      builder: (_) => LunaChatScreen(cardId: cardId, engine: _engine),
    );
  }

  Future<void> _createRole() async {
    if (_creatingRole) return;
    setState(() => _creatingRole = true);
    try {
      final bool? created = await Navigator.of(context).push<bool>(
        LunaGlassPageRoute<bool>(
          builder: (_) => const PersonaScreen(isCreating: true),
        ),
      );
      if (created == true && mounted) {
        showLunaToast(context, '已添加角色', anchor: LunaToastAnchor.floating);
      }
    } catch (_) {
      if (mounted) showLunaToast(context, '无法添加角色', isError: true);
    } finally {
      if (mounted) setState(() => _creatingRole = false);
    }
  }

  Future<void> _deleteRole(String cardId) async {
    if (PocketRole.owns(LunaRustBridge.characterCard(cardId))) return;
    try {
      await _engine.deleteRoleChat(cardId);
      await LunaRustBridge.deleteCharacterCardEntry(cardId);
      if (_android) runLunaDetached(_refreshGroups(), LunaEvent.storageFailed);
      if (mounted) {
        showLunaToast(
          context,
          '已删除角色',
          isDestructive: true,
          anchor: LunaToastAnchor.floating,
        );
      }
    } catch (_) {
      if (mounted) {
        showLunaToast(
          context,
          '删除角色失败',
          isError: true,
          anchor: LunaToastAnchor.floating,
        );
      }
    }
  }

  Future<void> _refreshGroups() async {
    await _engine.waitForHistoryReady();
    if (mounted) await _groups.refresh();
  }

  Future<void> _createGroup() async {
    if (_navigatingGroup) return;
    _navigatingGroup = true;
    try {
      final route = LunaGlassPageRoute<GroupDetailsDto>(
        builder: (_) => const LunaGroupEditorScreen.create(),
      );
      final details = await Navigator.of(context).push(route);
      await route.completed;
      if (details != null && mounted) {
        _groups.updateDetails(details);
        await _showGroup(details);
      }
    } finally {
      _navigatingGroup = false;
    }
  }

  Future<void> _openGroup(LunaGroupListEntry entry) async {
    if (_navigatingGroup) return;
    _navigatingGroup = true;
    try {
      await _showGroup(entry.details);
    } finally {
      _navigatingGroup = false;
    }
  }

  Future<void> _showGroup(GroupDetailsDto details) async {
    await _engine.waitForHistoryReady();
    if (!mounted) return;
    final id = details.group.groupId;
    if (_groups.detailsFor(id) == null) _groups.updateDetails(details);
    final route = LunaGlassPageRoute<void>(
      builder: (_) => LunaGroupChatScreen(
        details: details,
        groups: _groups,
        privateChatRoute: _roleChatRoute,
      ),
    );
    _activeGroupRoute = (id: id, route: route);
    try {
      await Navigator.of(context).push(route);
      _groups.setVisible(id, false);
      await route.completed;
    } finally {
      if (mounted) _groups.close(id);
      if (_activeGroupRoute?.route == route) _activeGroupRoute = null;
    }
  }

  Future<void> _manageGroup(String id, {required bool delete}) async {
    try {
      await (delete ? _groups.delete(id) : _groups.clear(id));
    } catch (_) {
      LunaDiagnostics.record(LunaEvent.storageFailed);
      if (mounted) {
        showLunaToast(context, delete ? '无法删除群聊' : '无法清空群聊', isError: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<LunaDockDestination> destinations = <LunaDockDestination>[
      LunaDockDestination(
        key: LunaHomePage.tabLunaKey,
        label: 'Luna',
        icon: (color, selected) =>
            LunaGlyph.chatTab(size: 22.5, color: color, filled: selected),
        progressIcon: (color, fill) =>
            LunaGlyph.chatTab(size: 22.5, color: color, fill: fill),
      ),
      LunaDockDestination(
        key: LunaHomePage.tabMomentsKey,
        label: '朋友圈',
        icon: (color, selected) =>
            LunaGlyph.momentsTab(size: 22.5, color: color, filled: selected),
        progressIcon: (color, fill) =>
            LunaGlyph.momentsTab(size: 22.5, color: color, fill: fill),
      ),
      LunaDockDestination(
        key: LunaHomePage.tabMeKey,
        label: '我',
        icon: (color, selected) =>
            LunaGlyph.meTab(size: 22.5, color: color, filled: selected),
        progressIcon: (color, fill) =>
            LunaGlyph.meTab(size: 22.5, color: color, fill: fill),
      ),
    ];

    return ValueListenableBuilder<AppearanceConfigDto>(
      valueListenable: LunaRustBridge.appearanceConfig,
      builder: (context, appearance, _) {
        final LunaResolvedTheme resolved = LunaThemeScope.of(context);
        final Color homeBackdropColor = resolved.homeBackgroundColor;
        final pocketAccess = _pocketAccess;

        final List<Widget> tabPages = <Widget>[
          ListenableBuilder(
            listenable: Listenable.merge([
              _engine,
              _groups,
              if (pocketAccess != null) ...[
                pocketAccess.controller,
                pocketAccess.registration,
              ],
            ]),
            builder: (context, _) => LunaChatListScreen(
              conversations: _engine.conversations,
              conversationPreview: _engine.conversationPreview,
              draftPreviewFor: _engine.draftPreviewForCard,
              isTypingFor: _engine.isTypingForCard,
              lastDeliveredReply: _engine.lastDeliveredReply,
              onOpenRole: _openRoleChat,
              onCreateRole: _createRole,
              onTogglePinRole: _engine.togglePinRole,
              onClearRoleChat: (cardId) async {
                if (PocketRole.owns(LunaRustBridge.characterCard(cardId))) return;
                try {
                  await _engine.clearRoleChat(cardId);
                  if (context.mounted) {
                    showLunaToast(
                      context,
                      '已清空聊天记录',
                      anchor: LunaToastAnchor.floating,
                    );
                  }
                } on String catch (error) {
                  if (context.mounted) {
                    showLunaToast(
                      context,
                      error,
                      isError: true,
                      anchor: LunaToastAnchor.floating,
                    );
                  }
                }
              },
              onDeleteRole: _deleteRole,
              onOpenPerlica: _openPerlica,
              perlicaPocketMode: pocketAccess != null,
              pocketAccess: pocketAccess,
              groups: _groups.entries,
              onCreateGroup: _createGroup,
              onOpenGroup: _openGroup,
              onTogglePinGroup: _groups.togglePin,
              onClearGroup: (id) => _manageGroup(id, delete: false),
              onDeleteGroup: (id) => _manageGroup(id, delete: true),
            ),
          ),
          MomentsScreen(profileReady: _profileReady),
          SettingsScreen(embeddedInTab: true, pocketAccess: pocketAccess),
        ];

        return Scaffold(
          backgroundColor: homeBackdropColor,
          resizeToAvoidBottomInset: false,
          body: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              Positioned.fill(
                child: AnimatedContainer(
                  duration: context.motionDuration(prism.fadeTabDuration),
                  curve: prism.Easing.standardDecelerate,
                  color: homeBackdropColor,
                ),
              ),
              for (int i = 0; i < _tabCount; i++)
                _LunaCrossFadeTabSlot(
                  key: ValueKey<int>(i),
                  active: i == _selectedTab,
                  animation: _tabOpacities[i],
                  child: tabPages[i],
                ),
              Positioned(
                left: 0.0,
                right: 0.0,
                bottom: 0.0,
                child: LunaWallpaperAvailability(
                  path: appearance.settingsBgImagePath,
                  builder: (BuildContext context, String? existingPath) {
                    final Brightness canvasBrightness = existingPath != null
                        ? resolved.brightness
                        : (LunaColors.isLight(homeBackdropColor)
                              ? Brightness.light
                              : Brightness.dark);
                    final LunaResolvedTheme dockResolved =
                        canvasBrightness == resolved.brightness
                        ? resolved
                        : LunaThemeResolver.resolve(
                            appearance,
                            platformBrightness: MediaQuery.platformBrightnessOf(
                              context,
                            ),
                            systemAccent: LunaMonetService.systemAccent.value,
                            brightnessOverride: canvasBrightness,
                          );
                    final Widget dock = LunaBackdropStyle(
                      solidColor: existingPath == null
                          ? homeBackdropColor
                          : null,
                      child: LunaFloatingNavigationDock(
                        destinations: destinations,
                        selectedIndex: _selectedTab,
                        accentColor: dockResolved.accentColor,
                        onSelected: _selectTab,
                      ),
                    );
                    return LunaThemeScope(
                      resolved: dockResolved,
                      child: prism.Theme(
                        data: dockResolved.prismTheme,
                        child: Theme(
                          data: dockResolved.materialTheme,
                          child: dock,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Persistent tab viewport slot that smoothly cross-fades (opacity + gentle
/// depth scale) between tabs while keeping each tab's state & scroll offset
/// alive and taking zero hit-test or ticker cost once fully hidden.
class _LunaCrossFadeTabSlot extends StatelessWidget {
  const _LunaCrossFadeTabSlot({
    super.key,
    required this.active,
    required this.animation,
    required this.child,
  });

  final bool active;
  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final bool disable = MediaQuery.disableAnimationsOf(context);
    return AnimatedBuilder(
      animation: animation,
      // The tab scales outside the cached layer; glass needs its screen coordinates each frame.
      child: LiquidGlassTransformScope(
        repaint: animation,
        child: RepaintBoundary(child: child),
      ),
      builder: (context, cachedChild) {
        final double v = animation.value.clamp(0.0, 1.0);
        final bool hidden = !active && v <= 0.004;
        final double scale = disable || !active ? 1.0 : 0.985 + 0.015 * v;
        // Removing the transform at rest would remount the entire tab.
        final slot = Transform.scale(
          scale: scale,
          child: Opacity(opacity: v, child: cachedChild),
        );
        return Offstage(
          offstage: hidden,
          child: TickerMode(
            enabled: !hidden,
            child: IgnorePointer(
              ignoring: !active,
              child: ExcludeSemantics(excluding: !active, child: slot),
            ),
          ),
        );
      },
    );
  }
}

/// Dedicated single-role continuous chat screen pushed via [LunaGlassPageRoute].
/// Top bar: back button (`←`), Liquid Glass character name/typing pill, and
/// role settings gear (`⚙`). Zero sidebar drawer or "new chat" concept.
