import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/perlica/pocket_role_hub.dart';
import 'package:luna/screens/voice_model_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_prism_localizations.dart';
import 'package:luna/theme/luna_theme.dart';

const _root = 'https://voice-settings.fixture.invalid/prefix/v1';
const _key = 'synthetic-voice-key';
const _tts = 'fixture-tts';
const _draftTts = 'fixture-unsaved-tts';
const _asr = 'fixture-asr';
const _style = 'fixture-pocket-voice';
const _sample = '喂，听得到吗？我在这儿。';
const _chat = 'fixture-private-chat-must-not-be-sent';
const _speed = 1.25;
const _fetch = Key('luna_voice_fetch');
const _preview = Key('luna_voice_preview');
const _verify = Key('luna_voice_verify');

VoiceConfig _voice({String base = _root, String tts = _tts}) => VoiceConfig(
  base,
  _key,
  tts,
  _asr,
  const {PocketRole.id: (voice: _style, speed: _speed)},
);

// An in-memory PCM WAV, not a microphone recording or a chat attachment.
Uint8List _wav() {
  final bytes = Uint8List(48)
    ..setAll(0, 'RIFF'.codeUnits)
    ..setAll(8, 'WAVEfmt '.codeUnits)
    ..setAll(36, 'data'.codeUnits);
  ByteData.sublistView(bytes)
    ..setUint32(4, 40, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 8000, Endian.little)
    ..setUint32(28, 16000, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(40, 4, Endian.little)
    ..setInt16(44, 16384, Endian.little)
    ..setInt16(46, -16384, Endian.little);
  return bytes;
}

class _Native extends Fake implements RustLibApi {
  _Native(this.library);

  final PersonaLibraryDto library;
  final unexpected = <Symbol>[];
  final catalog = <({String base, String key})>[];
  final syntheses = <({
    String base,
    String key,
    String model,
    String voice,
    double speed,
    String text,
  })>[];
  final transcriptions = <({
    String base,
    String key,
    String model,
    List<int> audio,
  })>[];
  final synthesis = Completer<Uint8List>();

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
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) =>
      const ProviderConfigDto(
        protocol: ApiProtocol.openAiCompatible,
        baseUrl: 'https://social-text.fixture.invalid/v1',
        primaryModel: '',
        models: [],
        hasApiKey: false,
        apiKeyPreview: '',
        contextLength: 262144,
        contextThreshold: 209715,
        reasoningEffort: ReasoningEffort.off,
      );

  @override
  EndpointValidationDto crateApiProviderConfigNormalizeAndValidateEndpoint({
    required ApiProtocol protocol,
    required String rawBaseUrl,
  }) {
    expect(protocol, ApiProtocol.openAiCompatible);
    final base = rawBaseUrl.trim();
    return EndpointValidationDto(
      isValid: true,
      normalizedBaseUrl: base,
      modelsEndpoint: '$base/models',
      chatEndpoint: '$base/chat/completions',
      isLoopback: false,
      errorMessage: '',
    );
  }

  @override
  Future<List<String>> crateApiVoiceVoiceModels({
    required String base,
    required String key,
  }) async {
    catalog.add((base: base, key: key));
    return ['fixture-listed-tts', 'fixture-listed-asr'];
  }

  @override
  Future<Uint8List> crateApiVoiceSynthesizeVoice({
    required String base,
    required String key,
    required String model,
    required String voice,
    required double speed,
    required String text,
  }) {
    syntheses.add((base: base, key: key, model: model, voice: voice, speed: speed, text: text));
    return synthesis.future;
  }

  @override
  Future<String> crateApiVoiceTranscribeVoice({
    required String base,
    required String key,
    required String model,
    required List<int> audio,
  }) async {
    transcriptions.add((base: base, key: key, model: model, audio: List.of(audio)));
    return 'synthetic-transcript';
  }
}

class _Fixture {
  _Fixture(this.tester);

  final WidgetTester tester;
  final navigator = GlobalKey<NavigatorState>();
  final before = _voice();
  final pocket = PerlicaPocketController();
  final registration = ValueNotifier(PocketRoleRegistration.registered);
  final owner = ValueNotifier<PerlicaPocketController?>(null);
  final played = <Uint8List>[];
  final voiceMethods = <String>[];
  final pocketMethods = <String>[];
  final vaultMethods = <String>[];
  late final _Native api;

  Finder get confirm => find.byKey(VoiceModelScreen.confirmNetworkKey);
  Finder get cancel => find.byKey(VoiceModelScreen.cancelNetworkKey);
  Finder dialogText(String value, {bool containing = false}) => find.descendant(
    of: find.byType(Dialog),
    matching: containing ? find.textContaining(value) : find.text(value),
  );

  Future<void> mount({bool fromReadAloud = false, bool ordinary = false}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.physicalSize = const Size(540, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(pocket.dispose);
    addTearDown(registration.dispose);
    addTearDown(owner.dispose);

    final defaultCard = LunaRustBridge.personaLibrary.value.cards.firstWhere((card) => card.isDefault);
    api = _Native(PersonaLibraryDto(
      activeCardId: defaultCard.id,
      cards: [defaultCard, PocketRole.registrationCard],
    ));
    addTearDown(LunaRustBridge.useMockPocketRoleApi(api));

    final previousAppearance = LunaRustBridge.appearanceConfig.value;
    final previousVoice = LunaVoice.config.value;
    final previousCall = LunaVoice.activeCall;
    final previousPlayback = LunaVoice.playing.value;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    LunaVoice.config.value = before;
    LunaVoice.activeCall = null;
    LunaVoice.playing.value = null;
    addTearDown(() {
      LunaRustBridge.appearanceConfig.value = previousAppearance;
      LunaVoice.config.value = previousVoice;
      LunaVoice.activeCall = previousCall;
      LunaVoice.playing.value = previousPlayback;
    });

    final messenger = tester.binding.defaultBinaryMessenger;
    void mock(String name, Future<Object?> Function(MethodCall) handler) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(channel, handler);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    mock('com.luna.luna/voice', (call) async {
      voiceMethods.add(call.method);
      switch (call.method) {
        case 'play':
          final args = call.arguments as Map<Object?, Object?>;
          played.add(Uint8List.fromList(args['wav'] as Uint8List));
          return true;
        case 'stop':
          return null;
        default:
          throw MissingPluginException(call.method);
      }
    });
    mock(PerlicaPocketBridge.channelName, (call) async {
      pocketMethods.add(call.method);
      throw MissingPluginException(call.method);
    });
    mock('com.luna.luna/vault', (call) async {
      vaultMethods.add(call.method);
      throw MissingPluginException(call.method);
    });

    owner.value = pocket;
    final access = PocketRoleAccess(
      controller: pocket,
      registration: registration,
      currentOwner: owner,
      chatRoute: () => MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text(_chat)),
      ),
    );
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
      home: ordinary
          ? VoiceModelScreen(cardId: defaultCard.id)
          : fromReadAloud
          ? Scaffold(body: Column(children: [
              const Text(_chat),
              PocketReadAloudSettingsTile(
                routeGuard: (child) => PocketOwnerBoundary(access: access, child: child),
                isOwnerCurrent: () => access.isCurrent,
                ownerChanges: access.currentOwner,
              ),
            ]))
          : access.hubPage(),
    ));
    await tester.pumpAndSettle();
    if (!ordinary) {
      if (fromReadAloud) expect(find.text(_chat), findsOneWidget);
      await tapKey(fromReadAloud ? PocketReadAloudSettingsTile.tileKey : PocketRoleHub.voiceSettingsKey);
    }
    final screen = tester.widget<VoiceModelScreen>(find.byType(VoiceModelScreen));
    expect(screen.cardId, ordinary ? defaultCard.id : PocketRole.id);
    expect(screen.confirmNetworkActions, !ordinary);
    expect(confirm, findsNothing);
    expectNoRequests();
  }

  Future<void> tap(Finder target) async {
    expect(target, findsOneWidget);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(Key key) => tap(find.byKey(key));

  Finder fieldWithValue(String value) => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.controller?.text == value,
  );

  Future<void> editTtsDraft() async {
    await tester.enterText(fieldWithValue(_tts), _draftTts);
    await tester.pumpAndSettle();
  }

  void disclose({required String method, required String endpoint}) {
    expect(confirm, findsOneWidget);
    expect(cancel, findsOneWidget);
    expect(dialogText('确认语音网络操作'), findsOneWidget);
    expect(dialogText('目的地：$endpoint'), findsOneWidget);
    expect(dialogText('协议：HTTPS · $method'), findsOneWidget);
    expect(dialogText('服务商可能留存请求或计费。不会发送对话或录音。'), findsOneWidget);
    expect(dialogText(_key, containing: true), findsNothing);
    expect(dialogText(_chat, containing: true), findsNothing);
  }

  void expectNoRequests() {
    expect(api.catalog, isEmpty);
    expect(api.syntheses, isEmpty);
    expect(api.transcriptions, isEmpty);
    expect(voiceMethods, isEmpty);
    expect(pocketMethods, isEmpty);
    expect(vaultMethods, isEmpty);
  }

  Future<void> changeDraftThenRestore() async {
    final controller = tester.widget<TextField>(fieldWithValue(_tts)).controller!;
    // A modal blocks normal input. An already queued field mutation may still
    // arrive, so change the real controller and restore it before the next frame.
    controller.text = 'replacement-tts';
    controller.text = _tts;
    await tester.pumpAndSettle();
  }

  Future<void> loadSynthesizedSample() async {
    api.synthesis.complete(_wav());
    await tester.pumpAndSettle();
  }

  Future<void> close() async {
    expect(identical(LunaVoice.config.value, before), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(api.unexpected, isEmpty);
    expect(pocketMethods, isEmpty);
    expect(vaultMethods, isEmpty);
    expect(voiceMethods.where((method) => method != 'play' && method != 'stop'), isEmpty);
    expect(tester.takeException(), isNull);
  }
}

enum _Boundary { edit, globalConfig, foreground, route, owner, role }

Future<void> _revoke(_Fixture h, _Boundary boundary) async {
  switch (boundary) {
    case _Boundary.edit:
      await h.changeDraftThenRestore();
    case _Boundary.globalConfig:
      LunaVoice.config.value = _voice(base: 'https://replacement.fixture.invalid/v1');
      LunaVoice.config.value = h.before;
    case _Boundary.foreground:
      h.tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      h.tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    case _Boundary.route:
      unawaited(h.navigator.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('cover the settings')),
      )));
      await h.tester.pumpAndSettle();
      h.navigator.currentState!.pop();
    case _Boundary.owner:
      h.owner.value = null;
    case _Boundary.role:
      final library = h.api.library;
      LunaRustBridge.personaLibrary.value = PersonaLibraryDto(
        activeCardId: library.activeCardId,
        cards: library.cards.where((card) => card.id != PocketRole.id).toList(),
      );
      LunaRustBridge.personaLibrary.value = library;
  }
  await h.tester.pumpAndSettle();
}

void main() {
  testWidgets('Pocket hub fetch discloses exact GET, cancel is quiet, and confirm is one-shot', (tester) async {
    final h = _Fixture(tester);
    await h.mount();
    await h.tapKey(_fetch);
    h.disclose(method: 'GET', endpoint: '$_root/models');
    expect(h.dialogText('获取语音模型列表'), findsOneWidget);
    expect(h.dialogText('范围：请求模型列表，不发送文本或音频。'), findsOneWidget);
    expect(h.dialogText(_sample, containing: true), findsNothing);
    h.expectNoRequests();
    await h.tap(h.cancel);
    h.expectNoRequests();

    await h.tapKey(_fetch);
    h.disclose(method: 'GET', endpoint: '$_root/models');
    // A second rapid tap while the dialog exits cannot replay the grant.
    final confirmationPoint = tester.getCenter(h.confirm);
    await tester.tapAt(confirmationPoint);
    await tester.tapAt(confirmationPoint);
    await tester.pumpAndSettle();
    expect(h.confirm, findsNothing);
    expect(h.api.catalog, [(base: _root, key: _key)]);
    expect(h.api.syntheses, isEmpty);
    expect(h.api.transcriptions, isEmpty);
    expect(h.voiceMethods, isEmpty);
    await h.close();
  });

  testWidgets('Pocket read-aloud entry separates audition and ASR consent', (tester) async {
    final h = _Fixture(tester);
    await h.mount(fromReadAloud: true);
    await h.editTtsDraft();
    await h.tapKey(_preview);
    h.disclose(method: 'POST', endpoint: '$_root/audio/speech');
    expect(h.dialogText('合成固定试听文字'), findsOneWidget);
    expect(h.dialogText('固定样例：$_sample'), findsOneWidget);
    expect(h.dialogText('模型：$_draftTts'), findsOneWidget);
    expect(h.dialogText('音色：$_style'), findsOneWidget);
    expect(h.dialogText('语速：1.25×'), findsOneWidget);
    h.expectNoRequests();
    await h.tap(h.cancel);
    h.expectNoRequests();

    await h.tapKey(_preview);
    await h.tap(h.confirm);
    expect(h.api.syntheses, [(
      base: _root, key: _key, model: _draftTts, voice: _style, speed: _speed, text: _sample,
    )]);
    expect(h.played, isEmpty);
    expect(h.api.transcriptions, isEmpty);
    await h.loadSynthesizedSample();
    expect(h.played, [_wav()]);
    expect(h.voiceMethods, ['play']);
    expect(h.api.transcriptions, isEmpty);

    await h.tapKey(_verify);
    h.disclose(method: 'POST', endpoint: '$_root/audio/transcriptions');
    expect(h.dialogText('识别本次生成的试听音频'), findsOneWidget);
    expect(h.dialogText('模型：$_asr'), findsOneWidget);
    expect(h.dialogText('音频大小：${_wav().length} 字节'), findsOneWidget);
    expect(h.api.transcriptions, isEmpty);
    await h.tap(h.cancel);
    expect(h.api.transcriptions, isEmpty);

    await h.tapKey(_verify);
    h.disclose(method: 'POST', endpoint: '$_root/audio/transcriptions');
    await h.tap(h.confirm);
    expect(h.api.transcriptions, hasLength(1));
    final sent = h.api.transcriptions.single;
    expect((base: sent.base, key: sent.key, model: sent.model), (base: _root, key: _key, model: _asr));
    expect(sent.audio, _wav(), reason: 'ASR receives only the synthetic TTS preview bytes.');
    expect(h.api.syntheses, hasLength(1));
    expect(h.api.catalog, isEmpty);
    expect(h.voiceMethods, ['play'], reason: 'No capture, recording, or permission channel call.');
    expect(find.byKey(_verify), findsNothing);
    await h.close();
  });

  for (final boundary in _Boundary.values) {
    testWidgets('${boundary.name} revokes a pending Pocket voice consent', (tester) async {
      final h = _Fixture(tester);
      await h.mount();
      await h.tapKey(_preview);
      h.disclose(method: 'POST', endpoint: '$_root/audio/speech');
      h.expectNoRequests();
      await _revoke(h, boundary);
      expect(h.confirm, findsNothing);
      h.expectNoRequests();
      await h.close();
    });

    testWidgets('${boundary.name} drops late Pocket TTS without playback or ASR preview', (tester) async {
      final h = _Fixture(tester);
      await h.mount();
      await h.tapKey(_preview);
      await h.tap(h.confirm);
      expect(h.api.syntheses, hasLength(1));
      await _revoke(h, boundary);
      await h.loadSynthesizedSample();
      expect(h.api.syntheses, hasLength(1));
      expect(h.api.transcriptions, isEmpty);
      expect(h.api.catalog, isEmpty);
      expect(h.voiceMethods, isEmpty);
      expect(h.played, isEmpty);
      expect(find.byKey(_verify), findsNothing);
      await h.close();
    });
  }

  testWidgets('foreground loss during consent dismissal still prevents dispatch', (tester) async {
    final h = _Fixture(tester);
    await h.mount();
    await h.tapKey(_preview);
    await tester.tap(h.confirm);
    await _revoke(h, _Boundary.foreground);
    expect(h.confirm, findsNothing);
    h.expectNoRequests();
    await h.close();
  });

  testWidgets('ordinary Luna voice settings keep the direct catalog action', (tester) async {
    final h = _Fixture(tester);
    await h.mount(ordinary: true);
    await h.tapKey(_fetch);
    expect(h.confirm, findsNothing);
    expect(h.api.catalog, [(base: _root, key: _key)]);
    expect(h.api.syntheses, isEmpty);
    expect(h.api.transcriptions, isEmpty);
    expect(h.voiceMethods, isEmpty);
    await h.close();
  });
}
