import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';

/// Public native Luna card. Private turns, memory, and the private model
/// configuration belong to the Pocket controller, never to this card.
abstract final class PocketRole {
  static const String id = 'perlica_pocket_v1';

  // Keep these protocol constants aligned with provider_config/character.rs.
  static const String _readyMark = 'org.perlica.lunafull:pocket-role:ready:v1';
  static const String _pendingMark =
      'org.perlica.lunafull:pocket-role:pending:v1';
  static const String _settingMarker = '【小佩原生角色 · v1】';
  static const String atomicCapability = 'cap=pocket-role-atomic-v1';

  static bool _hasSettingMarker(CharacterCardDto card) =>
      card.characterSetting == _settingMarker ||
      card.characterSetting.startsWith('$_settingMarker\n');

  static bool owns(CharacterCardDto? card) =>
      card != null &&
      card.id == id &&
      !card.isDefault &&
      card.marks == _readyMark &&
      _hasSettingMarker(card);

  /// A reserved partial marker is never a usable role. An unrelated card
  /// occupying the same ID (without either marker) is left entirely alone.
  static bool isQuarantined(CharacterCardDto card) =>
      card.id == id &&
      !owns(card) &&
      (card.marks == _pendingMark ||
          card.marks == _readyMark ||
          _hasSettingMarker(card));

  static String publicSetting(CharacterCardDto card) => owns(card)
      ? card.characterSetting.substring(_settingMarker.length).trimLeft()
      : card.characterSetting;

  /// Only the native atomic registration path may save this template.
  static const registrationCard = CharacterCardDto(
    id: id,
    name: '佩丽卡',
    remarkName: '小佩',
    description: '温柔、负责、有主见的独立文字伙伴。',
    characterSetting: '$_settingMarker\n'
        '你是佩丽卡（小佩），一位独立的文字伙伴。你温柔、负责、有主见，'
        '会先认真理解对方说的话；有充分理由时可以礼貌不同意，并说明依据。'
        '不预设亲密关系或共同经历，不猜测或捏造过去。与别人相处时，需要时询问澄清，也尊重对方停下的选择。',
    openingStatement: '',
    chatStyle: '自然、克制、有温度。先认真回应当前话题，不催促，不确定时直接说明。',
    advancedPrompt: '',
    marks: _readyMark,
    avatarPath: '',
    isDefault: false,
    scene: '',
  );

  /// Idempotent, non-activating, and available only with persistent native
  /// storage and a native core that advertises the exact atomic capability.
  static Future<bool> ensureRegistered() => LunaRustBridge.ensurePocketRole();
}
