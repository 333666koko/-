import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart';

const _active = 'other-perlica';

CharacterCardDto _card(String id, {String marks = '', String setting = ''}) =>
    CharacterCardDto(
      id: id,
      name: '佩丽卡',
      remarkName: '',
      description: '',
      characterSetting: setting,
      openingStatement: '',
      chatStyle: '',
      advancedPrompt: '',
      marks: marks,
      avatarPath: '',
      isDefault: false,
      scene: '',
    );

class _PocketRoleApi extends Fake implements RustLibApi {
  _PocketRoleApi({this.hasCapability = true, CharacterCardDto? existing})
    : persisted = [_card(_active), if (existing != null) existing];

  final bool hasCapability;
  final List<CharacterCardDto> persisted;
  int writes = 0;
  int providerReads = 0;
  bool loseFirstAck = false;
  Completer<void>? blockSave;
  final started = Completer<void>();

  @override
  String crateApiLunaCoreEngineStatus() => hasCapability
      ? 'fixture-ready;${PocketRole.atomicCapability}'
      : 'fixture-ready;${PocketRole.atomicCapability}-wrong-version';

  @override
  PersonaLibraryDto crateApiProviderConfigLoadPersonaLibrary() =>
      PersonaLibraryDto(activeCardId: _active, cards: List.of(persisted));

  @override
  Future<PersonaLibraryDto> crateApiProviderConfigSaveCharacterCard({
    required CharacterCardDto card,
    required bool setActive,
  }) async {
    expect(setActive, isFalse);
    expect(PocketRole.owns(card), isTrue);
    writes++;
    if (!started.isCompleted) started.complete();
    if (blockSave case final blocker?) await blocker.future;
    persisted.add(card);
    if (loseFirstAck) {
      loseFirstAck = false;
      throw StateError('fixture simulated lost acknowledgment');
    }
    return crateApiProviderConfigLoadPersonaLibrary();
  }

  @override
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) {
    expect(cardId, PocketRole.id);
    providerReads++;
    return const ProviderConfigDto(
      protocol: ApiProtocol.openAiCompatible,
      baseUrl: 'https://api.openai.com/v1',
      primaryModel: '',
      models: [],
      hasApiKey: false,
      apiKeyPreview: '',
      contextLength: 262144,
      contextThreshold: 209715,
      reasoningEffort: ReasoningEffort.off,
    );
  }

  @override
  ImageProviderConfigDto crateApiProviderConfigLoadImageProviderConfig({
    String? cardId,
  }) {
    expect(cardId, PocketRole.id);
    providerReads++;
    return const ImageProviderConfigDto(
      protocol: ImageApiProtocol.openAiImages,
      baseUrl: 'https://api.openai.com/v1',
      primaryModel: '',
      models: [],
      quality: ImageQuality.auto,
      hasApiKey: false,
      apiKeyPreview: '',
      inheritsTextApiKey: false,
    );
  }

  @override
  String? crateApiProviderConfigLoadModelKeySlot({
    required String cardId,
    required bool image,
  }) {
    expect(cardId, PocketRole.id);
    return null;
  }
}

void main() {
  test('ownership needs the reserved ID and both version markers', () {
    final card = PocketRole.registrationCard;
    expect(PocketRole.owns(card), isTrue);
    expect(PocketRole.publicSetting(card), startsWith('你是佩丽卡'));
    expect(PocketRole.owns(_card(PocketRole.id)), isFalse);
    expect(PocketRole.owns(_card(PocketRole.id, marks: card.marks)), isFalse);
    expect(PocketRole.owns(_card(_active, marks: card.marks, setting: card.characterSetting)), isFalse);
  });

  test('old native binary and an ordinary ID collision never write', () async {
    final old = _PocketRoleApi(hasCapability: false);
    final restore = LunaRustBridge.useMockPocketRoleApi(old);
    try {
      expect(await PocketRole.ensureRegistered(), isFalse);
      expect(old.writes, 0);
    } finally {
      restore();
    }
    final existing = _card(PocketRole.id);
    final conflict = _PocketRoleApi(existing: existing);
    addTearDown(LunaRustBridge.useMockPocketRoleApi(conflict));
    expect(await PocketRole.ensureRegistered(), isFalse);
    expect(conflict.writes, 0);
    expect(LunaRustBridge.characterCard(PocketRole.id), same(existing));
  });

  test('serial registration publishes only after the native save and leaves ordinary active', () async {
    final api = _PocketRoleApi()..blockSave = Completer<void>();
    addTearDown(LunaRustBridge.useMockPocketRoleApi(api));
    final first = PocketRole.ensureRegistered();
    final second = PocketRole.ensureRegistered();
    await api.started.future;
    expect(LunaRustBridge.characterCard(PocketRole.id), isNull);
    expect(LunaRustBridge.activeCharacterCard.id, _active);
    api.blockSave!.complete();
    expect(await Future.wait([first, second]), [true, true]);
    expect(api.writes, 1);
    expect(api.providerReads, 2);
    expect(LunaRustBridge.personaLibrary.value.cards, hasLength(2));
    expect(PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id)), isTrue);

    await LunaRustBridge.selectCharacterCard(PocketRole.id);
    expect(LunaRustBridge.activeCharacterCard.id, _active);
    await expectLater(
      LunaRustBridge.saveCharacterCardEntry(_card(PocketRole.id)),
      throwsStateError,
    );
    expect(api.writes, 1);
  });

  test('cold publication hides pending; lost acknowledgment does not duplicate writes', () async {
    final pending = _card(
      PocketRole.id,
      marks: 'org.perlica.lunafull:pocket-role:pending:v1',
      setting: PocketRole.registrationCard.characterSetting,
    );
    final prior = _PocketRoleApi(existing: pending);
    final restore = LunaRustBridge.useMockPocketRoleApi(prior);
    try {
      expect(LunaRustBridge.characterCard(PocketRole.id), isNull);
      expect(await PocketRole.ensureRegistered(), isFalse);
      expect(prior.writes, 0);
    } finally {
      restore();
    }

    final api = _PocketRoleApi()..loseFirstAck = true;
    addTearDown(LunaRustBridge.useMockPocketRoleApi(api));
    expect(await PocketRole.ensureRegistered(), isFalse);
    expect(LunaRustBridge.characterCard(PocketRole.id), isNull);
    expect(await PocketRole.ensureRegistered(), isTrue);
    expect(PocketRole.owns(LunaRustBridge.characterCard(PocketRole.id)), isTrue);
    expect(api.writes, 1);
  });
}
