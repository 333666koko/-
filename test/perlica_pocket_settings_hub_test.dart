import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PlatformInt64;
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/luna_chat_screen.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/screens/customize_screen.dart';
import 'package:luna/screens/image_model_screen.dart';
import 'package:luna/screens/voice_model_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/api/moments.dart';
import 'package:luna/src/rust/api/proactive.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_prism_localizations.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_cute_controls.dart';

const _privateEndpoint = 'https://pocket-private.fixture.invalid/v1';
const _textEndpoint = 'https://luna-social-text.fixture.invalid/v1';
const _imageEndpoint = 'https://luna-social-image.fixture.invalid/v1';
const _voiceEndpoint = 'https://luna-global-voice.fixture.invalid/v1';
const _voiceScreenKey = Key('luna_voice_model_screen');
const _ordinaryVoiceEntryKey = Key('luna_voice_model_entry');

const _collision = CharacterCardDto(
  id: PocketRole.id,
  name: '佩丽卡',
  remarkName: '小佩',
  description: '同名、同 ID，非小佩登记角色',
  characterSetting: '合成的普通角色',
  openingStatement: '',
  chatStyle: '',
  advancedPrompt: '',
  marks: '',
  avatarPath: '',
  isDefault: false,
  scene: '',
);

// Only local reads, validation, and an empty runtime key pool are permitted.
// Record even attempted methods that production might catch and suppress.
class _ReadOnlyNative extends Fake implements RustLibApi {
  _ReadOnlyNative(this.library);

  PersonaLibraryDto library;
  final unexpected = <Symbol>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    unexpected.add(invocation.memberName);
    throw StateError('Unexpected native operation: ${invocation.memberName}');
  }

  @override
  String crateApiLunaCoreEngineStatus() => 'fixture;${PocketRole.atomicCapability}';

  @override
  PersonaLibraryDto crateApiProviderConfigLoadPersonaLibrary() => library;

  @override
  Future<String> crateApiGroupChatGetUserNickname() async => '';

  @override
  Future<String> crateApiGroupChatGetUserGender() async => '';

  @override
  Future<List<BackgroundInboxEventDto>>
  crateApiProactiveListPendingInboxEvents() async => [];

  @override
  Future<List<DetachedJobStatusDto>> crateApiProactiveListActiveDetachedJobs() async => [];

  @override
  Future<List<ProactiveGroupConfigDto>> crateApiProactiveListProactiveGroupConfigs({
    required PlatformInt64 nowMs,
    required int localOffsetMinutes,
  }) async => [];

  @override
  Future<List<MomentDto>> crateApiMomentsMomentsBefore({PlatformInt64? before}) async => [];

  @override
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) =>
      ProviderConfigDto(
        protocol: ApiProtocol.openAiCompatible,
        baseUrl: cardId == PocketRole.id ? _textEndpoint : '',
        primaryModel: cardId == PocketRole.id ? 'fixture-social-text' : '',
        models: const [],
        hasApiKey: false,
        apiKeyPreview: '',
        contextLength: 262144,
        contextThreshold: 209715,
        reasoningEffort: ReasoningEffort.off,
      );

  @override
  ImageProviderConfigDto crateApiProviderConfigLoadImageProviderConfig({String? cardId}) =>
      ImageProviderConfigDto(
        protocol: ImageApiProtocol.openAiImages,
        baseUrl: cardId == PocketRole.id ? _imageEndpoint : '',
        primaryModel: cardId == PocketRole.id ? 'fixture-social-image' : '',
        models: const [],
        quality: ImageQuality.auto,
        hasApiKey: false,
        apiKeyPreview: '',
        inheritsTextApiKey: false,
      );

  @override
  String? crateApiProviderConfigLoadModelKeySlot({
    required String cardId,
    required bool image,
  }) => null;

  @override
  String crateApiProviderConfigDefaultBaseUrlForProtocol({
    required ApiProtocol protocol,
  }) => 'https://default.fixture.invalid/v1';

  @override
  void crateApiProviderConfigSetRuntimeModelKeys({
    required bool image,
    required List<String> slotIds,
    required List<String> secrets,
    String? legacySlot,
  }) {
    expect(slotIds, isEmpty);
    expect(secrets, isEmpty);
    expect(legacySlot, isNull);
  }

  EndpointValidationDto _validate(String base) => EndpointValidationDto(
    isValid: true,
    normalizedBaseUrl: base,
    modelsEndpoint: '$base/models',
    chatEndpoint: '$base/completions',
    isLoopback: false,
    errorMessage: '',
  );

  @override
  EndpointValidationDto crateApiProviderConfigNormalizeAndValidateEndpoint({
    required ApiProtocol protocol,
    required String rawBaseUrl,
  }) => _validate(rawBaseUrl);

  @override
  EndpointValidationDto crateApiProviderConfigNormalizeAndValidateImageEndpoint({
    required ImageApiProtocol protocol,
    required String rawBaseUrl,
  }) => _validate(rawBaseUrl);
}

class _Journey {
  _Journey(this.tester);

  final WidgetTester tester;
  final navigator = GlobalKey<NavigatorState>();
  final owner = ValueNotifier<PerlicaPocketController?>(null);
  final pocket = PerlicaPocketController();
  final pocketCalls = <String>[];
  final unexpectedPlatform = <String>[];
  late final _ReadOnlyNative api;

  static const voice = VoiceConfig(
    _voiceEndpoint,
    '',
    'fixture-shared-tts',
    'fixture-shared-stt',
    {PocketRole.id: (voice: 'fixture-pocket-style', speed: 1.0)},
  );

  Future<void> mount({CharacterCardDto card = PocketRole.registrationCard}) async {
    final defaultCard = LunaRustBridge.personaLibrary.value.cards.firstWhere((card) => card.isDefault);
    api = _ReadOnlyNative(PersonaLibraryDto(activeCardId: defaultCard.id, cards: [defaultCard, card]));
    addTearDown(LunaRustBridge.useMockPocketRoleApi(api));

    final previousAppearance = LunaRustBridge.appearanceConfig.value;
    final previousVoice = LunaVoice.config.value;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    LunaVoice.config.value = voice;
    addTearDown(() {
      LunaRustBridge.appearanceConfig.value = previousAppearance;
      LunaVoice.config.value = previousVoice;
    });

    final messenger = tester.binding.defaultBinaryMessenger;
    void mock(String name, Future<Object?> Function(MethodCall) handler) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(channel, handler);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }

    mock(PerlicaPocketBridge.channelName, (call) async {
      pocketCalls.add(call.method);
      if (call.method != 'status') throw MissingPluginException(call.method);
      return {
        'configured': true,
        'provider': 'fixture-private',
        'endpoint': _privateEndpoint,
        'model': 'fixture-private-text',
        'revision': 'fixture-private-revision',
        'history': false,
        'recall': false,
        'initiative': false,
      };
    });
    mock('com.luna.luna/vault', (call) async {
      if (call.method == 'loadApiKeySet') return <String, Object?>{};
      unexpectedPlatform.add('vault/${call.method}');
      throw MissingPluginException(call.method);
    });
    mock('com.luna.luna/background', (call) async {
      switch (call.method) {
        case 'consumeInitialDeepLink':
        case 'consumeGroupDeepLink':
          return null;
        case 'listActiveDetachedJobs':
          return <Object?>[];
        default:
          unexpectedPlatform.add('background/${call.method}');
          throw MissingPluginException(call.method);
      }
    });
    for (final channel in ['voice', 'perlica_pocket_backup', 'perlica_inbox_display', 'perlica_local_reminder']) {
      mock('com.luna.luna/$channel', (call) async {
        if (channel != 'perlica_local_reminder' || call.method != 'status') {
          unexpectedPlatform.add('$channel/${call.method}');
        }
        throw MissingPluginException(call.method);
      });
    }

    addTearDown(pocket.dispose);
    addTearDown(owner.dispose);
    owner.value = pocket;
    await pocket.initialize();
    expect(pocket.ready, isTrue);

    tester.view.physicalSize = const Size(540, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final resolved = LunaThemeResolver.resolve(
      LunaRustBridge.appearanceConfig.value,
      platformBrightness: Brightness.light,
    );
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      localizationsDelegates: lunaLocalizationsDelegates,
      supportedLocales: const [Locale('zh'), Locale('en')],
      theme: resolved.materialTheme,
      builder: (_, child) => LunaPrismHost(resolved: resolved, child: child!),
      home: ValueListenableBuilder<PerlicaPocketController?>(
        valueListenable: owner,
        builder: (_, controller, _) => LunaHomePage(perlicaPocket: controller),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(Key key, {bool warnIfMissed = true}) async {
    final target = find.byKey(key);
    expect(target, findsOneWidget);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target, warnIfMissed: warnIfMissed);
    await tester.pumpAndSettle();
  }

  Future<void> pop() async {
    expect(await navigator.currentState!.maybePop(), isTrue);
    await tester.pumpAndSettle();
  }

  Future<void> openGear() async {
    await tap(PerlicaInboxTile.tileKey);
    expect(tester.widget<PocketChat>(find.byType(PocketChat)).controller, same(pocket));
    await tap(PocketChat.settingsKey);
    expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
    expect(find.byType(PocketSettings), findsNothing);
  }

  void expectPrivateForm() {
    expect(tester.widget<PocketSettings>(find.byType(PocketSettings)).controller, same(pocket));
    expect(tester.widget<TextField>(find.byKey(PocketSettings.endpointKey)).controller!.text, _privateEndpoint);
    expect(tester.widget<TextField>(find.byKey(PocketSettings.modelKey)).controller!.text, 'fixture-private-text');
    expect(find.byType(CustomizeScreen), findsNothing);
    expect(find.byType(VoiceModelScreen), findsNothing);
  }

  void collide() {
    api.library = PersonaLibraryDto(
      activeCardId: api.library.activeCardId,
      cards: [api.library.cards.first, _collision],
    );
    LunaRustBridge.personaLibrary.value = api.library;
  }

  Future<void> finish() async {
    expect(LunaRustBridge.activeCharacterCard.id, api.library.activeCardId);
    expect(LunaVoice.config.value, same(voice));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(pocketCalls, ['status'], reason: 'Only the initial local status read is allowed.');
    expect(api.unexpected, isEmpty);
    expect(unexpectedPlatform, isEmpty);
    expect(tester.takeException(), isNull);
  }
}

Finder _fieldValue(String value) => find.byWidgetPredicate(
  (widget) => widget is EditableText && !widget.obscureText && widget.controller.text == value,
);

void main() {
  testWidgets('Home Pocket gear splits private, per-card social, and global voice settings', (tester) async {
    final journey = _Journey(tester);
    await journey.mount();
    await journey.openGear();

    await journey.tap(PocketRoleHub.privateSettingsKey);
    journey.expectPrivateForm();
    await journey.pop();

    await journey.tap(PocketRoleHub.socialModelKey);
    expect(tester.widget<CustomizeScreen>(find.byType(CustomizeScreen)).cardId, PocketRole.id);
    expect(find.byKey(_ordinaryVoiceEntryKey), findsNothing);
    expect(find.byType(PocketSettings), findsNothing);
    expect(find.text('fixture-social-text'), findsOneWidget);
    expect(find.text('fixture-social-image'), findsOneWidget);

    await journey.tap(CustomizeScreen.textModelEntryKey);
    expect(tester.widget<TextModelConfigScreen>(find.byType(TextModelConfigScreen)).cardId, PocketRole.id);
    expect(_fieldValue(_textEndpoint), findsOneWidget);
    expect(_fieldValue(_privateEndpoint), findsNothing);
    await journey.pop();

    await journey.tap(CustomizeScreen.imageModelEntryKey);
    expect(tester.widget<ImageModelConfigScreen>(find.byType(ImageModelConfigScreen)).cardId, PocketRole.id);
    expect(_fieldValue(_imageEndpoint), findsOneWidget);
    expect(_fieldValue(_privateEndpoint), findsNothing);
    await journey.pop();
    await journey.pop();

    await journey.tap(PocketRoleHub.voiceSettingsKey);
    expect(find.byKey(_voiceScreenKey), findsOneWidget);
    expect(tester.widget<VoiceModelScreen>(find.byType(VoiceModelScreen)).cardId, PocketRole.id);
    expect(_fieldValue(_voiceEndpoint), findsOneWidget);
    expect(_fieldValue(_privateEndpoint), findsNothing);
    expect(find.byType(PocketSettings), findsNothing);
    expect(find.byType(CustomizeScreen), findsNothing);
    await journey.pop();
    await journey.pop();
    expect(find.byType(PocketChat), findsOneWidget);
    expect(find.byType(LunaChatScreen), findsNothing);
    await journey.finish();
  });

  testWidgets('a reserved-ID collision disables social and voice, not private setup', (tester) async {
    final journey = _Journey(tester);
    await journey.mount(card: _collision);
    expect(PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id)), isFalse);
    await journey.openGear();
    expect(find.byKey(PocketRoleHub.socialModelKey), findsNothing);
    final voiceRow = find.byWidgetPredicate(
      (widget) => widget is LunaSettingsRow && widget.rowKey == PocketRoleHub.voiceSettingsKey,
    );
    expect(tester.widget<LunaSettingsRow>(voiceRow).onTap, isNull);
    await journey.tap(PocketRoleHub.voiceSettingsKey, warnIfMissed: false);
    expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
    expect(find.byType(VoiceModelScreen), findsNothing);
    expect(find.byType(CustomizeScreen), findsNothing);
    await journey.tap(PocketRoleHub.privateSettingsKey);
    journey.expectPrivateForm();
    await journey.finish();
  });

  for (final destination in [PocketRoleHub.socialModelKey, PocketRoleHub.voiceSettingsKey]) {
    testWidgets('open $destination closes when the registered card is replaced', (tester) async {
      final journey = _Journey(tester);
      await journey.mount();
      await journey.openGear();
      await journey.tap(destination);
      expect(find.byKey(destination == PocketRoleHub.socialModelKey ? CustomizeScreen.screenKey : _voiceScreenKey), findsOneWidget);

      journey.collide();
      await tester.pumpAndSettle();
      expect(find.byKey(PocketRoleSettingsUnavailable.screenKey), findsOneWidget);
      expect(find.byType(CustomizeScreen), findsNothing);
      expect(find.byType(VoiceModelScreen), findsNothing);
      expect(find.byType(EditableText), findsNothing);
      await journey.pop();
      expect(find.byKey(PocketRoleHub.screenKey), findsOneWidget);
      expect(find.byKey(PocketRoleHub.socialModelKey), findsNothing);
      await journey.finish();
    });
  }

  for (final form in [CustomizeScreen.textModelEntryKey, CustomizeScreen.imageModelEntryKey]) {
    testWidgets('nested social form $form is removed on a card collision', (tester) async {
      final journey = _Journey(tester);
      await journey.mount();
      await journey.openGear();
      await journey.tap(PocketRoleHub.socialModelKey);
      await journey.tap(form);
      final editor = form == CustomizeScreen.textModelEntryKey
          ? find.byType(TextModelConfigScreen)
          : find.byType(ImageModelConfigScreen);
      expect(editor, findsOneWidget);
      journey.collide();
      await tester.pumpAndSettle();
      expect(editor, findsNothing);
      expect(find.byKey(PocketRoleSettingsUnavailable.screenKey), findsOneWidget);
      await journey.finish();
    });
  }

  testWidgets('replacing the real Home owner closes the gear hub and private form without rebinding', (tester) async {
    final journey = _Journey(tester);
    await journey.mount();
    await journey.openGear();
    await journey.tap(PocketRoleHub.privateSettingsKey);
    journey.expectPrivateForm();

    final replacement = PerlicaPocketController();
    addTearDown(replacement.dispose);
    journey.owner.value = replacement;
    await tester.pumpAndSettle();
    expect(find.byKey(PocketPrivateUnavailable.screenKey), findsOneWidget);
    expect(find.byType(PocketSettings), findsNothing);
    expect(find.byType(EditableText), findsNothing);

    await journey.pop();
    expect(find.byKey(PocketPrivateUnavailable.screenKey), findsOneWidget);
    expect(find.byType(PocketRoleHub), findsNothing);
    expect(find.byType(PocketChat, skipOffstage: false), findsNothing);
    expect(find.byType(LunaChatScreen), findsNothing);
    await journey.finish();
  });
}
