part of '../luna_rust_bridge.dart';

extension LunaCardDisplayName on CharacterCardDto {
  String get displayName {
    final remark = remarkName.trim();
    if (remark.isNotEmpty) return remark;
    final fallback = name.trim();
    return fallback.isEmpty ? 'Luna' : fallback;
  }
}

abstract final class _LunaProfileBridge {
  static const CharacterCardDto _defaultCharacterCard = CharacterCardDto(
    id: 'luna_default',
    name: 'Luna',
    remarkName: '',
    description: '温柔自然、细腻懂你的深夜陪伴者',
    characterSetting: '',
    openingStatement: '',
    chatStyle: '',
    advancedPrompt: '',
    marks: '',
    avatarPath: '',
    isDefault: true,
    scene: '',
  );

  static final ValueNotifier<PersonaLibraryDto> personaLibrary =
      ValueNotifier<PersonaLibraryDto>(
        const PersonaLibraryDto(
          activeCardId: 'luna_default',
          cards: <CharacterCardDto>[_defaultCharacterCard],
        ),
      );

  static String get defaultCharacterCardId => personaLibrary.value.cards
      .firstWhere((card) => card.isDefault, orElse: () => _defaultCharacterCard)
      .id;

  static final ValueNotifier<AppearanceConfigDto> appearanceConfig =
      ValueNotifier<AppearanceConfigDto>(lunaDefaultAppearance);

  static Future<void>? _roleWrites;

  static Future<T> _writeRole<T>(Future<T> Function() write) {
    final pending = _roleWrites;
    final operation = pending == null
        ? Future.sync(write)
        : pending.then((_) => write());
    late final Future<void> tail;
    void release() {
      if (identical(_roleWrites, tail)) _roleWrites = null;
    }

    tail = operation.then<void>(
      (_) => release(),
      onError: (Object _, StackTrace _) => release(),
    );
    _roleWrites = tail;
    return operation;
  }

  static void _requireCard(String cardId) {
    if (characterCard(cardId) == null) throw StateError('未找到对应的角色卡');
  }

  static CharacterCardDto get activeCharacterCard {
    final PersonaLibraryDto lib = personaLibrary.value;
    for (final CharacterCardDto c in lib.cards) {
      if (c.id == lib.activeCardId) return c;
    }
    return lib.cards.isNotEmpty ? lib.cards.first : _defaultCharacterCard;
  }

  /// Display name shown in the chat top Liquid Glass pill (`remarkName` when set,
  /// otherwise the character's `name`).
  static String get activeDisplayName => displayNameFor(null);

  static String displayNameFor(String? cardId) {
    final card = cardId == null ? activeCharacterCard : characterCard(cardId);
    return card?.displayName ?? 'Luna';
  }

  static CharacterCardDto? characterCard(String id) {
    for (final card in personaLibrary.value.cards) {
      if (card.id == id) return card;
    }
    return null;
  }

  static PersonaLibraryDto _publishNativePersona(PersonaLibraryDto source) {
    final cards = source.cards
        .where((card) => !PocketRole.isQuarantined(card))
        .toList(growable: false);
    final activeIsOrdinary = cards.any(
      (card) => card.id == source.activeCardId && !PocketRole.owns(card),
    );
    final library = activeIsOrdinary && cards.length == source.cards.length
        ? source
        : PersonaLibraryDto(
            activeCardId: activeIsOrdinary
                ? source.activeCardId
                : cards
                          .where((card) => card.isDefault)
                          .firstOrNull
                          ?.id ??
                      cards.where((card) => !PocketRole.owns(card)).firstOrNull?.id ??
                      _defaultCharacterCard.id,
            cards: List<CharacterCardDto>.unmodifiable(cards),
          );
    if (library != personaLibrary.value) personaLibrary.value = library;
    return library;
  }

  static Future<bool> ensurePocketRole() => _writeRole(() async {
    await LunaRustBridge.ensureInitialized();
    if (!LunaRustBridge.hasMemoryStorage ||
        !LunaRustBridge.status
            .split(';')
            .skip(1)
            .contains(PocketRole.atomicCapability)) {
      // Old native libraries use template inheritance even for this exact ID.
      return false;
    }
    try {
      final before = loadPersonaLibrary();
      final existing = before.cards.where((card) => card.id == PocketRole.id);
      if (existing.length > 1) return false;
      if (existing.firstOrNull case final card?) {
        if (!PocketRole.owns(card)) return false;
        if (!PocketRole.owns(characterCard(PocketRole.id))) {
          _publishNativePersona(before);
        }
        return true; // Never reset a deliberately configured social model.
      }

      // The advertised Rust capability makes this an insert-only atomic write
      // with both bindings explicitly empty, or an atomic pending recovery.
      final committed = await saveCharacterCard(
        card: PocketRole.registrationCard,
        setActive: false,
      );
      final registered = committed.cards.where((card) => card.id == PocketRole.id);
      if (registered.length != 1 || !PocketRole.owns(registered.single)) {
        return false;
      }
      final text = loadProviderConfig(cardId: PocketRole.id);
      final image = loadImageProviderConfig(cardId: PocketRole.id);
      if (loadModelKeySlot(cardId: PocketRole.id, image: false) != null ||
          loadModelKeySlot(cardId: PocketRole.id, image: true) != null ||
          text.hasApiKey ||
          text.primaryModel.isNotEmpty ||
          text.models.isNotEmpty ||
          image.hasApiKey ||
          image.inheritsTextApiKey ||
          image.primaryModel.isNotEmpty ||
          image.models.isNotEmpty) {
        return false;
      }
      _LunaModelBridge._textModels[PocketRole.id]?.value = text;
      _LunaModelBridge._imageModels[PocketRole.id]?.value = image;
      _LunaModelBridge._connectionTests[PocketRole.id]?.value = null;
      _publishNativePersona(committed);
      return true;
    } catch (_) {
      return false;
    }
  });

  static bool _isProtectedPocketCard(CharacterCardDto? card) =>
      PocketRole.owns(card) ||
      (card != null && PocketRole.isQuarantined(card));

  /// Creates or updates a structured Operit-inspired roleplay character card.
  static Future<PersonaLibraryDto> saveCharacterCardEntry(
    CharacterCardDto card, {
    bool setActive = true,
    bool existingOnly = false,
  }) => _writeRole(() async {
    await LunaRustBridge.ensureInitialized();
    if (existingOnly) _requireCard(card.id);
    if (_isProtectedPocketCard(card) ||
        _isProtectedPocketCard(characterCard(card.id.trim()))) {
      throw StateError('小佩原生角色的公开档案为只读');
    }
    if (LunaRustBridge._initialized) {
      final PersonaLibraryDto lib = _publishNativePersona(
        await saveCharacterCard(card: card, setActive: setActive),
      );
      await LunaRustBridge._refreshActiveMemory();
      return lib;
    }
    // Headless test fallback
    final PersonaLibraryDto prev = personaLibrary.value;
    final String id = card.id.trim().isEmpty
        ? 'card_${prev.cards.length + 1}'
        : card.id.trim();
    final String name = card.name.trim().isEmpty ? 'Luna' : card.name.trim();
    final CharacterCardDto clean = CharacterCardDto(
      id: id,
      name: name,
      remarkName: card.remarkName.trim(),
      description: card.description.trim(),
      characterSetting: card.characterSetting.trim(),
      openingStatement: card.openingStatement.trim(),
      chatStyle: card.chatStyle.trim(),
      advancedPrompt: card.advancedPrompt.trim(),
      marks: card.marks.trim(),
      avatarPath: card.avatarPath.trim(),
      isDefault: card.isDefault,
      scene: card.scene.trim(),
    );
    final List<CharacterCardDto> nextCards = <CharacterCardDto>[];
    bool replaced = false;
    for (final CharacterCardDto item in prev.cards) {
      if (item.id == id) {
        nextCards.add(clean);
        replaced = true;
      } else {
        nextCards.add(item);
      }
    }
    if (!replaced) {
      final template = prev.activeCardId;
      for (final scope in LunaModelKeyScope.values) {
        _LunaModelBridge._fallbackSlots[(id, scope)] =
            _LunaModelBridge._keySlot(scope, template);
      }
      _LunaModelBridge.textModelFor(id)
          .value = _LunaModelBridge.textModelFor(template)
          .value;
      _LunaModelBridge.imageModelFor(id)
          .value = _LunaModelBridge.imageModelFor(template)
          .value;
      nextCards.add(clean);
    }
    final String nextActiveId = setActive ? id : prev.activeCardId;
    final PersonaLibraryDto nextLib = PersonaLibraryDto(
      activeCardId: nextActiveId,
      cards: List<CharacterCardDto>.unmodifiable(nextCards),
    );
    return _publishFallbackPersona(nextLib);
  });

  static Future<void> importCharacterCardEntries(
    List<CharacterCardImportDto> cards,
  ) => _writeRole(() async {
    _publishNativePersona(await importCharacterCards(cards: cards));
  });

  /// Switches active roleplay character card.
  static Future<PersonaLibraryDto> selectCharacterCard(String cardId) =>
      _writeRole(() async {
        await LunaRustBridge.ensureInitialized();
        if (_isProtectedPocketCard(characterCard(cardId.trim()))) {
          return personaLibrary.value;
        }
        if (LunaRustBridge._initialized) {
          final PersonaLibraryDto lib = _publishNativePersona(
            await selectActiveCharacterCard(cardId: cardId),
          );
          await LunaRustBridge._refreshActiveMemory();
          return lib;
        }
        final PersonaLibraryDto prev = personaLibrary.value;
        if (!prev.cards.any((CharacterCardDto c) => c.id == cardId)) {
          return prev;
        }
        final PersonaLibraryDto nextLib = PersonaLibraryDto(
          activeCardId: cardId,
          cards: prev.cards,
        );
        return _publishFallbackPersona(nextLib);
      });

  /// Creates a new character card with a unique display name and returns it.
  static Future<CharacterCardDto> createCharacterCardEntry({
    String? name,
    bool setActive = false,
  }) async {
    final before = personaLibrary.value;
    final beforeIds = {for (final c in before.cards) c.id};
    final index = before.cards.length + 1;
    final library = await saveCharacterCardEntry(
      CharacterCardDto(
        id: '',
        name: (name == null || name.trim().isEmpty)
            ? '新角色 $index'
            : name.trim(),
        remarkName: '',
        description: '',
        characterSetting: '',
        openingStatement: '',
        chatStyle: '',
        advancedPrompt: '',
        marks: '',
        avatarPath: '',
        isDefault: false,
        scene: '',
      ),
      setActive: setActive,
    );
    return library.cards.firstWhere(
      (card) => !beforeIds.contains(card.id),
      orElse: () => library.cards.last,
    );
  }

  /// Deletes a non-default character card.
  static Future<PersonaLibraryDto> deleteCharacterCardEntry(String cardId) =>
      _writeRole(() async {
        await LunaRustBridge.ensureInitialized();
        if (_isProtectedPocketCard(characterCard(cardId.trim()))) {
          throw StateError('不能从普通角色库删除小佩原生身份');
        }
        final String? oldAvatarPath = characterCard(cardId)?.avatarPath;
        if (LunaRustBridge._initialized) {
          if (characterCard(cardId)?.isDefault == false) {
            _LunaMemoryBridge.cancelMemoryMaintenance(cardId: cardId);
          }
          try {
            final library = await deleteCharacterCard(cardId: cardId);
            return _publishNativePersona(library);
          } finally {
            // The card and model state are committed before SQLite cleanup.
            final library = loadPersonaLibrary();
            if (!library.cards.any((card) => card.id == cardId)) {
              _LunaModelBridge._forgetCardModels(cardId);
              if (oldAvatarPath != null && oldAvatarPath.isNotEmpty) {
                unawaited(LunaChatStorage.deleteCharacterAvatar(oldAvatarPath));
              }
            }
            _publishNativePersona(library);
            await LunaRustBridge._refreshActiveMemory();
          }
        }
        final PersonaLibraryDto prev = personaLibrary.value;
        final List<CharacterCardDto> remaining = prev.cards
            .where((CharacterCardDto c) => c.id != cardId || c.isDefault)
            .toList(growable: false);
        final String nextActive =
            remaining.any((c) => c.id == prev.activeCardId)
            ? prev.activeCardId
            : remaining.firstWhere((card) => card.isDefault).id;
        if (remaining.length != prev.cards.length) {
          _LunaMemoryBridge._fallbackMemoryVaults.remove(cardId);
          _LunaModelBridge._forgetCardModels(cardId);
          if (oldAvatarPath != null && oldAvatarPath.isNotEmpty) {
            unawaited(LunaChatStorage.deleteCharacterAvatar(oldAvatarPath));
          }
        }
        final PersonaLibraryDto nextLib = PersonaLibraryDto(
          activeCardId: nextActive,
          cards: remaining,
        );
        return _publishFallbackPersona(nextLib);
      });

  static String sceneForCard(String cardId) =>
      characterCard(cardId)?.scene ?? '';

  static Future<SceneDraftResultDto> generateSceneDraft({
    String? cardId,
    required String name,
    required String description,
    required String characterSetting,
    required String chatStyle,
    required String currentScene,
    required String userHint,
    String? previousScene,
    int? requestId,
  }) async {
    await LunaRustBridge.ensureInitialized();
    final request = SceneDraftRequestDto(
      cardId: cardId,
      name: name,
      description: description,
      characterSetting: characterSetting,
      chatStyle: chatStyle,
      currentScene: currentScene,
      userHint: userHint,
      previousScene: previousScene,
    );
    if (LunaRustBridge.sceneWriterOverrideForTest case final override?) {
      return override(request);
    }
    if (!LunaRustBridge._initialized || !LunaRustBridge._modelApiReady) {
      return const SceneDraftResultDto(
        ok: false,
        sceneText: '',
        errorMessage: '请先配置文本模型后再使用 AI 帮写场景',
        usedModel: '',
      );
    }
    return generateCharacterSceneDraft(
      request: request,
      apiKeyOverride: null,
      requestId: requestId,
    );
  }

  static Future<PersonaDraftResultDto> generatePersonaDraft(
    PersonaDraftRequestDto request, {
    int? requestId,
  }) async {
    await LunaRustBridge.ensureInitialized();
    if (LunaRustBridge.personaWriterOverrideForTest case final override?) {
      return override(request);
    }
    if (!LunaRustBridge._initialized || !LunaRustBridge._modelApiReady) {
      return const PersonaDraftResultDto(
        ok: false,
        personaText: '',
        errorMessage: '请先配置文本模型后再使用 AI 帮写人设',
        usedModel: '',
      );
    }
    return generateCharacterPersonaDraft(
      request: request,
      apiKeyOverride: null,
      requestId: requestId,
    );
  }

  static PersonaLibraryDto _publishFallbackPersona(PersonaLibraryDto nextLib) {
    personaLibrary.value = nextLib;
    final CharacterCardDto active = activeCharacterCard;
    _LunaMemoryBridge.activeCharacterMemory.value =
        _LunaMemoryBridge._fallbackMemoryFor(active.id, active.name);
    return nextLib;
  }

  /// Persists global appearance configuration atomically in Rust and updates UI live.
  static Future<void> _appearanceWrites = Future<void>.value();
  static int _appearanceRevision = 0;

  static Future<AppearanceConfigDto> updateAppearance(
    AppearanceConfigDto nextConfig,
  ) {
    final revision = ++_appearanceRevision;
    appearanceConfig.value = nextConfig;
    final saved = _appearanceWrites.then((_) async {
      await LunaRustBridge.ensureInitialized();
      if (!LunaRustBridge._initialized) return nextConfig;
      return saveAppearanceConfig(config: nextConfig);
    });
    _appearanceWrites = saved.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return saved.then(
      (config) {
        if (revision == _appearanceRevision) appearanceConfig.value = config;
        return config;
      },
      onError: (Object error, StackTrace trace) {
        if (revision == _appearanceRevision && LunaRustBridge._initialized) {
          appearanceConfig.value = loadAppearanceConfig();
        }
        throw error;
      },
    );
  }
}
