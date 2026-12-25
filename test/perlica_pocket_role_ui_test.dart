import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/luna_chat_screen.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/main.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/screens/customize_screen.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/screens/role_settings_screen.dart';
import 'package:luna/screens/settings_screen.dart';
import 'package:luna/screens/startup_agreement.dart';
import 'package:luna/services/luna_background_bridge.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/theme/luna_theme.dart';

class _LocalStatus extends PerlicaPocketBridge {
  int reads = 0;

  @override
  Future<Map<String, Object?>> status() async {
    reads++;
    return {
      'configured': false,
      'provider': '',
      'endpoint': '',
      'model': '',
      'revision': '',
      'history': false,
      'recall': false,
      'initiative': false,
    };
  }
}

CharacterCardDto _sameName(String id) => CharacterCardDto(
  id: id,
  name: '佩丽卡',
  remarkName: '小佩',
  description: '普通角色预览',
  characterSetting: '测试普通人设',
  openingStatement: '',
  chatStyle: '',
  advancedPrompt: '',
  marks: '',
  avatarPath: '',
  isDefault: false,
  scene: '',
);

void _seedLibrary(List<CharacterCardDto> cards) {
  final original = LunaRustBridge.personaLibrary.value;
  final defaultCard = original.cards.firstWhere((card) => card.isDefault);
  LunaRustBridge.personaLibrary.value = PersonaLibraryDto(
    activeCardId: defaultCard.id,
    cards: [defaultCard, ...cards],
  );
  addTearDown(() => LunaRustBridge.personaLibrary.value = original);
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pop(WidgetTester tester) async {
  await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
  await tester.pumpAndSettle();
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const vault = MethodChannel('com.luna.luna/vault');
  var agreement = LunaStartupAgreement.version;

  setUp(() {
    agreement = LunaStartupAgreement.version;
    messenger.setMockMethodCallHandler(vault, (call) async {
      if (call.method == 'loadAgreementVersion') return agreement;
      throw MissingPluginException();
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(vault, null));

  testWidgets('agreement blocks Home and Pocket initialization', (tester) async {
    agreement = 0;
    final bridge = _LocalStatus();
    final pocket = PerlicaPocketController(bridge: bridge);
    addTearDown(pocket.dispose);
    await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(bridge.reads, 0);
    expect(find.byType(LunaHomePage), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('real Pocket row, touchpoints and deep link share the injected controller', (tester) async {
    // Synthetic fixture representing the already committed native DTO. The
    // widget never synthesizes a card; native registration has separate tests.
    _seedLibrary([PocketRole.registrationCard, _sameName('ordinary_same_name')]);
    final activeBefore = LunaRustBridge.activeCharacterCard.id;
    final pocket = PerlicaPocketController(bridge: _LocalStatus());
    addTearDown(pocket.dispose);
    await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
    await tester.pumpAndSettle();

    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
    expect(find.byType(PerlicaInboxTile), findsNothing);
    expect(find.byKey(LunaChatListScreen.roleTileKey('ordinary_same_name')), findsOneWidget);
    expect(LunaRustBridge.activeCharacterCard.id, activeBefore);
    await _tap(tester, find.byKey(PerlicaInboxTile.tileKey));
    expect(tester.widget<PocketChat>(find.byType(PocketChat)).controller, same(pocket));
    expect(find.byType(LunaChatScreen), findsNothing);
    await _tap(tester, find.byKey(PocketChat.settingsKey));
    expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
    expect(find.byKey(PocketRoleHub.privateChatKey), findsNothing);
    await _tap(tester, find.byKey(PocketRoleHub.privateSettingsKey));
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));
    await _pop(tester);
    await _pop(tester);
    await _pop(tester);

    await _tap(tester, find.byKey(LunaHomePage.tabMeKey));
    await _tap(tester, find.byKey(SettingsScreen.pocketPrivateEntryKey));
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));
    await _pop(tester);
    await _tap(tester, find.byKey(SettingsScreen.pocketRoleEntryKey));
    expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
    await _tap(tester, find.byKey(PocketRoleHub.privateSettingsKey));
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));
    await _pop(tester);
    await _tap(tester, find.byKey(PocketRoleHub.socialModelKey));
    expect(tester.widget<CustomizeScreen>(find.byType(CustomizeScreen)).cardId, PocketRole.id);
    expect(find.byType(PocketSettings), findsNothing);
    expect(find.byKey(const Key('luna_voice_model_entry')), findsNothing);
    await _pop(tester);
    await _tap(tester, find.byKey(PocketRoleHub.publicProfileKey));
    expect(find.byKey(PocketPublicProfile.screenKey), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    expect(find.textContaining('org.perlica.lunafull:pocket-role'), findsNothing);
    await _pop(tester);
    await _tap(tester, find.byKey(PocketRoleHub.privateChatKey));
    expect(tester.widget<PocketChat>(find.byType(PocketChat)).controller, same(pocket));
    await _pop(tester);
    await _pop(tester);

    await _tap(tester, find.byKey(SettingsScreen.personaEntryKey));
    await _tap(tester, find.byKey(const ValueKey(PocketRole.id)));
    expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
    expect(find.byKey(RoleSettingsScreen.clearChatButtonKey), findsNothing);
    await _pop(tester);
    await _tap(tester, find.byKey(const ValueKey('ordinary_same_name')));
    expect(find.byKey(RoleSettingsScreen.clearChatButtonKey), findsOneWidget);
    expect(find.byKey(RoleSettingsScreen.memoryRowKey), findsOneWidget);
    await _tap(tester, find.byKey(RoleSettingsScreen.modelRowKey));
    expect(find.byKey(const Key('luna_voice_model_entry')), findsOneWidget);
    await _pop(tester);
    await _pop(tester);
    await _pop(tester);
    await _tap(tester, find.byKey(SettingsScreen.memoryEntryKey));
    await _tap(tester, find.byKey(const ValueKey(PocketRole.id)));
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));

    LunaBackgroundBridge.onNotificationDeepLink!(PocketRole.id);
    await tester.pumpAndSettle();
    expect(tester.widget<PocketChat>(find.byType(PocketChat)).controller, same(pocket));
    expect(LunaRustBridge.activeCharacterCard.id, activeBefore);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reservation collision is ordinary; unavailable registry leaves Pocket fallback', (tester) async {
    _seedLibrary([_sameName(PocketRole.id)]);
    final pocket = PerlicaPocketController(bridge: _LocalStatus());
    addTearDown(pocket.dispose);
    await tester.pumpWidget(LunaApp(perlicaPocket: pocket));
    await tester.pumpAndSettle();
    expect(find.byType(PerlicaInboxTile), findsOneWidget);
    expect(find.textContaining('社交角色未登记'), findsOneWidget);
    expect(find.byKey(LunaChatListScreen.roleTileKey(PocketRole.id)), findsOneWidget);
    await _tap(tester, find.byKey(PerlicaInboxTile.tileKey));
    expect(tester.widget<PocketChat>(find.byType(PocketChat)).controller, same(pocket));
    await _pop(tester);

    LunaBackgroundBridge.onNotificationDeepLink!(PocketRole.id);
    await tester.pumpAndSettle();
    expect(tester.widget<LunaChatScreen>(find.byType(LunaChatScreen)).cardId, PocketRole.id);
    expect(find.byType(PocketChat), findsNothing);
    expect(PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id)), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ordinary build keeps legacy route and fails closed for committed Pocket card', (tester) async {
    _seedLibrary([PocketRole.registrationCard]);
    // Direct Home (no injected owner) keeps this test independent of the
    // PERLICA_POCKET --dart-define used by a production APK.
    await tester.pumpWidget(MaterialApp(theme: buildLunaTheme(), home: const LunaHomePage()));
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(PerlicaInboxTile.tileKey));
    expect(find.byType(PerlicaScreen), findsOneWidget);
    expect(find.byType(PocketChat), findsNothing);
    await _pop(tester);
    await _tap(tester, find.byKey(LunaChatListScreen.roleTileKey(PocketRole.id)));
    expect(find.byKey(PocketPrivateUnavailable.screenKey), findsOneWidget);
    expect(find.byType(LunaChatScreen), findsNothing);
    await _pop(tester);
    await _tap(tester, find.byKey(LunaHomePage.tabMeKey));
    expect(find.byKey(SettingsScreen.pocketPrivateEntryKey), findsNothing);
    expect(find.byKey(SettingsScreen.pocketRoleEntryKey), findsNothing);
    expect(find.byKey(SettingsScreen.personaEntryKey), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reserved row never requests ordinary conversation preview or draft', (tester) async {
    final registered = PocketRole.registrationCard;
    final ordinary = _sameName('ordinary');
    _seedLibrary([registered, ordinary]);
    final pocket = PerlicaPocketController(bridge: _LocalStatus());
    final owner = ValueNotifier<PerlicaPocketController?>(pocket);
    final registration = ValueNotifier(PocketRoleRegistration.registered);
    addTearDown(pocket.dispose);
    addTearDown(owner.dispose);
    addTearDown(registration.dispose);
    final access = PocketRoleAccess(
      controller: pocket,
      registration: registration,
      currentOwner: owner,
      chatRoute: () => MaterialPageRoute<void>(builder: (_) => const SizedBox.shrink()),
    );
    var cleared = false;
    var deleted = false;
    await tester.pumpWidget(MaterialApp(
      theme: buildLunaTheme(),
      home: LunaChatListScreen(
        conversations: [
          LunaConversationSummary(id: 'synthetic', title: 'internal', characterCardId: registered.id, isPinned: true, hasUnread: true),
        ],
        conversationPreview: (id) => throw StateError('Must never query $id'),
        draftPreviewFor: (id) {
          if (id == registered.id) throw StateError('Must not query pocket draft');
          return id == ordinary.id ? '普通同名角色草稿' : null;
        },
        onOpenRole: (_) {},
        onCreateRole: () {},
        onTogglePinRole: (_) {},
        onClearRoleChat: (_) async {
          cleared = true;
        },
        onDeleteRole: (_) async {
          deleted = true;
        },
        onOpenPerlica: () {},
        pocketAccess: access,
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('普通同名角色草稿', findRichText: true), findsOneWidget);
    expect(find.textContaining('私聊模型未配置', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.longPress(find.byKey(PerlicaInboxTile.tileKey));
    await tester.pumpAndSettle();
    expect(find.text('小佩设置'), findsOneWidget);
    expect(find.text('删除角色'), findsNothing);
    expect(find.text('清空聊天记录'), findsNothing);
    expect(cleared, isFalse);
    expect(deleted, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('stale owner boundary closes private settings instead of rebinding', (tester) async {
    final pocket = PerlicaPocketController(bridge: _LocalStatus());
    final replacement = PerlicaPocketController(bridge: _LocalStatus());
    final owner = ValueNotifier<PerlicaPocketController?>(pocket);
    final registration = ValueNotifier(PocketRoleRegistration.unavailable);
    addTearDown(pocket.dispose);
    addTearDown(replacement.dispose);
    addTearDown(owner.dispose);
    addTearDown(registration.dispose);
    final access = PocketRoleAccess(
      controller: pocket,
      registration: registration,
      currentOwner: owner,
      chatRoute: () => MaterialPageRoute<void>(builder: (_) => const SizedBox.shrink()),
    );
    await tester.pumpWidget(MaterialApp(theme: buildLunaTheme(), home: access.settingsPage()));
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));
    owner.value = replacement;
    await tester.pumpAndSettle();
    expect(find.byType(PocketSettings), findsNothing);
    expect(find.byKey(PocketPrivateUnavailable.screenKey), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
