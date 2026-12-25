// Opt-in Linux integration test, not a host-device or network test.
// Run from Luna/ with the supplied Linux native core (FRB 2.13.0):
//   FRB_DART_LOAD_EXTERNAL_LIBRARY_NATIVE_LIB_DIR=/absolute/lib/dir \
//     flutter test --no-pub \
//       --dart-define=POCKET_REAL_LIB=/absolute/lib/dir/librust_lib_luna.so \
//       test/native_pocket_real_bridge_test.dart
// Only the Android storage/vault MethodChannel is simulated. All Rust API
// calls, including startup, registration, and SQLite access, use the real FRB
// entrypoint. Do not run this against a user-supplied data directory.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_diagnostics.dart';
import 'package:luna/services/luna_model_keys.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/group_chat.dart' as group;
import 'package:luna/src/rust/api/luna_core.dart' as core;
import 'package:luna/src/rust/api/moments.dart' as moments;
import 'package:luna/src/rust/api/provider_config.dart' as config;

const _lib = String.fromEnvironment('POCKET_REAL_LIB');
const _loaderEnv = 'FRB_DART_LOAD_EXTERNAL_LIBRARY_NATIVE_LIB_DIR';
const _vault = MethodChannel('com.luna.luna/vault');
const _ordinary = config.CharacterCardDto(
  id: 'card_native_abi_ordinary',
  name: 'Synthetic ordinary character',
  remarkName: 'Fixture ordinary',
  description: 'Synthetic profile for native ABI verification',
  characterSetting: 'Synthetic setting only',
  openingStatement: 'Synthetic opening',
  chatStyle: 'Synthetic style',
  advancedPrompt: '',
  marks: 'Synthetic notes',
  avatarPath: '',
  isDefault: false,
  scene: 'Synthetic scene',
);
const _textModel = config.ModelCatalogEntry(
  id: 'fixture-text-model',
  displayName: 'fixture-text-model',
  ownedBy: 'fixture',
  isManual: true,
);
const _imageModel = config.ModelCatalogEntry(
  id: 'fixture-image-model',
  displayName: 'fixture-image-model',
  ownedBy: 'fixture',
  isManual: true,
);

// Snapshot fields rather than DTO ==: generated equality compares model lists
// by identity even across two decodes of the same native state.
Map<String, Object?> _modelState(String id) {
  final text = config.loadProviderConfig(cardId: id);
  final image = config.loadImageProviderConfig(cardId: id);
  return {
    'textProtocol': text.protocol,
    'textUrl': text.baseUrl,
    'textPrimary': text.primaryModel,
    'textModels': text.models,
    'textHasKey': text.hasApiKey,
    'textPreview': text.apiKeyPreview,
    'textSlot': config.loadModelKeySlot(cardId: id, image: false),
    'contextLength': text.contextLength,
    'contextThreshold': text.contextThreshold,
    'reasoning': text.reasoningEffort,
    'imageProtocol': image.protocol,
    'imageUrl': image.baseUrl,
    'imagePrimary': image.primaryModel,
    'imageModels': image.models,
    'imageQuality': image.quality,
    'imageHasKey': image.hasApiKey,
    'imagePreview': image.apiKeyPreview,
    'imageInheritsText': image.inheritsTextApiKey,
    'imageSlot': config.loadModelKeySlot(cardId: id, image: true),
  };
}

void _expectIsolatedModels(
  config.ProviderConfigDto text,
  config.ImageProviderConfigDto image,
) {
  expect(text.hasApiKey, isFalse);
  expect(text.apiKeyPreview, isEmpty);
  expect(text.primaryModel, isEmpty);
  expect(text.models, isEmpty);
  expect(image.hasApiKey, isFalse);
  expect(image.apiKeyPreview, isEmpty);
  expect(image.inheritsTextApiKey, isFalse);
  expect(image.primaryModel, isEmpty);
  expect(image.models, isEmpty);
}

void _expectRegisteredLibrary(config.PersonaLibraryDto before,
    config.PersonaLibraryDto after) {
  expect(after.activeCardId, before.activeCardId);
  expect(after.cards, hasLength(before.cards.length + 1));
  expect(after.cards.where((card) => card.id != PocketRole.id),
      orderedEquals(before.cards));
  final owned = after.cards.where((card) => card.id == PocketRole.id);
  expect(owned, hasLength(1));
  expect(PocketRole.owns(owned.single), isTrue);
  expect(owned.single, PocketRole.registrationCard);
}

void _expectNativeIsolation() {
  _expectIsolatedModels(
    config.loadProviderConfig(cardId: PocketRole.id),
    config.loadImageProviderConfig(cardId: PocketRole.id),
  );
  expect(config.loadModelKeySlot(cardId: PocketRole.id, image: false), isNull);
  expect(config.loadModelKeySlot(cardId: PocketRole.id, image: true), isNull);
}

void main() {
  // Ordinary suites do not register this test or load any dynamic library.
  if (_lib.isEmpty || !Platform.isLinux) return;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  test('real FRB: atomic Pocket registration, disk reload and local social APIs',
      () async {
    // The production RustLib.init() loader supports this environment override.
    // Require it to resolve to exactly the opted-in library: no project file
    // changes, silent fallback to an older .so, or working-directory changes.
    expect(_lib, startsWith('/'), reason: 'POCKET_REAL_LIB must be absolute');
    final lib = File(_lib);
    expect(lib.existsSync(), isTrue, reason: 'Supplied native core does not exist');
    final directory = Platform.environment[_loaderEnv];
    expect(directory, isNotNull, reason: 'Set $_loaderEnv to the native core directory');
    expect(directory, isNotEmpty);
    expect(directory, startsWith('/'));
    final loaderFile = File.fromUri(
      Uri.directory(directory!).resolve('librust_lib_luna.so'),
    );
    expect(loaderFile.existsSync(), isTrue,
        reason: 'FRB Linux loader cannot find librust_lib_luna.so in $_loaderEnv');
    expect(loaderFile.resolveSymbolicLinksSync(), lib.resolveSymbolicLinksSync(),
        reason: 'FRB loader does not point at POCKET_REAL_LIB');
    // Surface native architecture/dependency load errors directly before the
    // production bridge's catch-all; production still initializes FRB itself.
    DynamicLibrary.open(lib.path);

    final root = await Directory.systemTemp.createTemp('pocket-real-frb-');
    final data = await Directory('${root.path}/data').create();
    final empty = await Directory('${root.path}/empty').create();
    addTearDown(() async {
      messenger.setMockMethodCallHandler(_vault, null);
      await root.delete(recursive: true); // Only this test-created root.
    });
    var storageRequests = 0;
    messenger.setMockMethodCallHandler(_vault, (call) async {
      switch (call.method) {
        case 'getStorageDir':
          storageRequests++;
          return data.path;
        case 'loadApiKeySet':
          final args = call.arguments as Map;
          // Fake values are deliberately inert synthetic strings. Returning
          // version 1 also exercises real legacy slot inheritance and ensures
          // the isolation test has populated pools, not trivially empty ones.
          switch (args['slot']) {
            case 'text':
              return {'version': 1, 'value': 'fixture-only-text-not-a-real-key'};
            case 'image':
              return {'version': 1, 'value': 'fixture-only-image-not-a-real-key'};
            case 'voice':
              return <String, Object?>{};
          }
      }
      throw UnsupportedError('Unexpected vault fixture call: ${call.method}');
    });

    await LunaRustBridge.ensureInitialized();
    expect(storageRequests, greaterThan(0), reason: 'Vault storage was not requested');
    expect(LunaRustBridge.hasNativeEngine, isTrue,
        reason: 'Production native initialization failed: ${LunaRustBridge.status}. '
            'Check FRB loader path, version/content hash, and native initialization.');
    expect(LunaRustBridge.hasMemoryStorage, isTrue,
        reason: 'Native initStorage did not complete for the temporary vault');
    expect(core.engineStatus(), LunaRustBridge.status);
    expect(core.engineStatus().split(';').skip(1), contains(PocketRole.atomicCapability));
    // Startup schedules proactive/memory reads without awaiting them. Observe
    // their publication, rather than triggering competing first-open SQLite
    // migrations ourselves. An unhandled production Future error remains an
    // error in the test's Zone (do not install an error-swallowing handler).
    final proactiveReady = Completer<void>();
    void checkProactive() {
      if (LunaRustBridge.proactiveConfigs.value.isNotEmpty &&
          !proactiveReady.isCompleted) {
        proactiveReady.complete();
      }
    }
    final proactive = LunaRustBridge.proactiveConfigs;
    proactive.addListener(checkProactive);
    try {
      checkProactive();
      await proactiveReady.future.timeout(const Duration(seconds: 10),
          onTimeout: () => throw StateError(
              'Production startup did not publish proactive configs'));
    } finally {
      proactive.removeListener(checkProactive);
    }
    // Now the local schema is known to have been opened by production. No
    // retry of startup is performed, and caught memory/deletion startup errors
    // must also be absent from the production diagnostics.
    await LunaRustBridge.loadMemoryVault();
    final startupEvents = LunaDiagnostics.entries.value.map((entry) => entry.event);
    expect(startupEvents, isNot(contains(LunaEvent.memoryReadFailed)));
    expect(startupEvents, isNot(contains(LunaEvent.memoryWriteFailed)));

    final initial = config.loadPersonaLibrary();
    expect(initial.cards.where((card) => card.id == PocketRole.id), isEmpty);
    expect(initial.cards.where((card) => card.id == _ordinary.id), isEmpty);
    final defaultId = initial.cards.singleWhere((card) => card.isDefault).id;
    expect(initial.activeCardId, defaultId);
    // Local config setters only validate URL syntax and persist data. No model
    // discovery, connection tests, chat, or AI moment invitation is called.
    // Seed via generated FRB config functions, deliberately avoiding the
    // UI setting operation's optional detached AI sticker-tagging scheduler.
    await config.saveProviderConfig(
      cardId: defaultId,
      protocol: config.ApiProtocol.openAiCompatible,
      baseUrl: 'http://127.0.0.1:1/v1',
      primaryModel: _textModel.id,
      models: [_textModel],
      contextLength: 16384,
      contextThreshold: 8192,
      reasoningEffort: config.ReasoningEffort.low,
    );
    await config.saveImageProviderConfig(
      cardId: defaultId,
      protocol: config.ImageApiProtocol.openAiImages,
      baseUrl: 'http://127.0.0.1:1/v1',
      primaryModel: _imageModel.id,
      models: [_imageModel],
      quality: config.ImageQuality.medium,
    );
    // Ordinary creation should inherit the populated ordinary template, in
    // contrast to the native Pocket registration.
    await LunaRustBridge.saveCharacterCardEntry(_ordinary);
    final before = config.loadPersonaLibrary();
    expect(before.activeCardId, _ordinary.id);
    expect(before.cards.singleWhere((card) => card.id == _ordinary.id), _ordinary);
    expect(LunaRustBridge.activeCharacterCard.id, _ordinary.id);
    expect(LunaRustBridge.characterCard(PocketRole.id), isNull);
    final ordinaryBefore = {
      for (final card in before.cards) card.id: _modelState(card.id),
    };
    for (final state in ordinaryBefore.values) {
      expect(state['textPrimary'], _textModel.id);
      expect(state['imagePrimary'], _imageModel.id);
      expect(state['textModels'], isNotEmpty);
      expect(state['imageModels'], isNotEmpty);
      expect(state['textHasKey'], isTrue);
      expect(state['imageHasKey'], isTrue);
      expect(state['textSlot'], 'legacy-0');
      expect(state['imageSlot'], 'legacy-0');
      expect(state['textPreview'], isNotEmpty);
      expect(state['imagePreview'], isNotEmpty);
    }

    // The production Flutter registration method calls the generated actual
    // saveCharacterCard(registrationCard, setActive:false), checks both
    // providers/bindings, and only then publishes its persona library.
    // Precreate listeners so this also exercises the cache publication path.
    final textNotifier = LunaRustBridge.textModelFor(PocketRole.id);
    final imageNotifier = LunaRustBridge.imageModelFor(PocketRole.id);
    expect(await Future.wait([
      PocketRole.ensureRegistered(),
      PocketRole.ensureRegistered(),
    ]), [true, true]);
    final committed = config.loadPersonaLibrary();
    _expectRegisteredLibrary(before, committed);
    _expectRegisteredLibrary(before, LunaRustBridge.personaLibrary.value);
    _expectNativeIsolation();
    _expectIsolatedModels(textNotifier.value, imageNotifier.value);
    expect(LunaRustBridge.isLiveProviderReadyFor(PocketRole.id), isFalse);
    expect(LunaRustBridge.isImageProviderReadyFor(PocketRole.id), isFalse);
    expect(LunaRustBridge.modelKeySelection(LunaModelKeyScope.text, PocketRole.id)?.activeIndex,
        isNull);
    expect(LunaRustBridge.modelKeySelection(LunaModelKeyScope.image, PocketRole.id)?.activeIndex,
        isNull);
    for (final id in ordinaryBefore.keys) {
      expect(_modelState(id), ordinaryBefore[id]);
    }
    await LunaRustBridge.selectCharacterCard(PocketRole.id);
    expect(LunaRustBridge.activeCharacterCard.id, _ordinary.id);
    expect(config.loadPersonaLibrary().activeCardId, _ordinary.id);

    final stateFile = File('${data.path}/luna_config/luna_state_v1.json');
    expect(await stateFile.exists(), isTrue);
    final committedBytes = await stateFile.readAsString();
    // Direct FRB ABI also rejects duplicate registration, instead of replacing
    // the published card. The friendly Flutter entrypoint is idempotent.
    await expectLater(config.saveCharacterCard(
      card: PocketRole.registrationCard, setActive: false,
    ), throwsA(anything));
    expect(await PocketRole.ensureRegistered(), isTrue);
    expect(await stateFile.readAsString(), committedBytes);

    expect(await group.listChatGroups(), isEmpty);
    final created = await group.createChatGroup(
      name: 'Synthetic native ABI group',
      announcement: '',
      members: [
        group.GroupMemberInput(cardId: PocketRole.id, nickname: 'Pocket fixture', roleSummary: ''),
        group.GroupMemberInput(cardId: _ordinary.id, nickname: 'Ordinary fixture', roleSummary: ''),
      ],
    );
    final groupId = created.group.groupId;
    expect(groupId, isNotEmpty);
    expect(created.group.memberCount, 2);
    expect(created.members.map((member) => member.cardId),
        unorderedEquals([PocketRole.id, _ordinary.id]));
    expect((await group.listChatGroups()).map((item) => item.groupId), [groupId]);
    expect(await moments.mutedMomentAuthors(), isEmpty);
    await moments.muteMomentAuthor(cardId: _ordinary.id, muted: true);
    await moments.muteMomentAuthor(cardId: PocketRole.id, muted: true);
    expect(await moments.mutedMomentAuthors(), unorderedEquals([_ordinary.id, PocketRole.id]));

    // Switch the real native config and SQLite store to a second EMPTY temp
    // root, then reopen the original root. This is stronger than rereading
    // the in-memory persona list, though not a different process launch.
    await config.initStorage(dataDir: empty.path);
    expect(config.loadPersonaLibrary().cards.where((card) => card.id == PocketRole.id), isEmpty);
    expect(await group.listChatGroups(), isEmpty);
    expect(await moments.mutedMomentAuthors(), isEmpty);
    await config.initStorage(dataDir: data.path);
    final reopened = config.loadPersonaLibrary();
    _expectRegisteredLibrary(before, reopened);
    _expectNativeIsolation();
    for (final id in ordinaryBefore.keys) {
      expect(_modelState(id), ordinaryBefore[id]);
    }
    expect(await PocketRole.ensureRegistered(), isTrue);
    expect(await stateFile.readAsString(), committedBytes);
    final persistedGroup = await group.loadChatGroup(groupId: groupId);
    expect(persistedGroup.group.name, created.group.name);
    expect(persistedGroup.members.map((member) => member.cardId),
        unorderedEquals([PocketRole.id, _ordinary.id]));
    expect(await moments.mutedMomentAuthors(), unorderedEquals([PocketRole.id, _ordinary.id]));
    await moments.muteMomentAuthor(cardId: PocketRole.id, muted: false);
    expect(await moments.mutedMomentAuthors(), [_ordinary.id]);
    await moments.muteMomentAuthor(cardId: _ordinary.id, muted: false);
    expect(await moments.mutedMomentAuthors(), isEmpty);
    _expectRegisteredLibrary(before, config.loadPersonaLibrary());
    _expectNativeIsolation();
  });
}
