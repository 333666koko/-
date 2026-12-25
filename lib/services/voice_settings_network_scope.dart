import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/voice_provider.dart';
import 'package:luna/src/rust/api/provider_config.dart';

const voiceSettingsSampleText = '喂，听得到吗？我在这儿。';

/// A disclosure only; does not hold a credential or grant network authority.
final class VoiceSettingsNetworkScope {
  const VoiceSettingsNetworkScope._({
    required this.endpoint,
    required this.method,
    required this.executionBase,
    required this.provider,
    required this.purpose,
    this.model,
    this.voice,
    this.audioBytes,
  });

  final String endpoint, method, executionBase, purpose;
  final VoiceProvider provider;
  final String? model, voice;
  final int? audioBytes;
}

/// Derive exactly what Rust voice.rs's Service, synthesis_request and
/// recognition_request select. Unknown input is never auto-corrected to
/// another destination. The caller must pass the same executionBase to Rust.
VoiceSettingsNetworkScope? resolveVoiceSettingsNetworkScope({
  required String action,
  required String base,
  required VoiceProvider provider,
  required String ttsModel,
  required String sttModel,
  required String voice,
  int? audioBytes,
}) {
  if (!const {'fetch', 'preview', 'verify'}.contains(action)) return null;
  try {
    final raw = Uri.tryParse(base.trim());
    if (raw == null || !raw.hasAuthority || raw.authority.contains('@') ||
        raw.hasQuery || raw.hasFragment || base.contains('\\')) return null;
    final check = LunaRustBridge.validateEndpoint(
      protocol: ApiProtocol.openAiCompatible, rawBaseUrl: base.trim(),
    );
    if (!check.isValid) return null;
    final normalized = Uri.parse(check.normalizedBaseUrl);
    if (normalized.host.isEmpty || normalized.authority.contains('@') ||
        normalized.hasQuery || normalized.hasFragment ||
        (normalized.scheme != 'https' && !(check.isLoopback && normalized.scheme == 'http')) ||
        VoiceProvider.of(check.normalizedBaseUrl) != provider) return null;
    final compatible = const {VoiceProvider.compatible, VoiceProvider.openAI, VoiceProvider.silicon}.contains(provider);
    var root = normalized.origin;
    if (compatible) {
      final catalog = Uri.tryParse(check.modelsEndpoint);
      if (catalog == null || !check.modelsEndpoint.endsWith('/models') ||
          catalog.origin != normalized.origin || catalog.authority.contains('@') ||
          catalog.hasQuery || catalog.hasFragment) return null;
      root = check.modelsEndpoint.substring(0, check.modelsEndpoint.length - '/models'.length)
          .replaceFirst(RegExp(r'/audio/(?:speech|transcriptions)$'), '');
    }
    final executionBase = base.trim();
    final deepSeek = provider == VoiceProvider.deepSeek;
    final controls = RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]');
    bool safeLabel(String value) => value.isNotEmpty && value.length <= 256 && !controls.hasMatch(value);
    switch (action) {
      case 'fetch':
        if (!provider.catalog) return null;
        return VoiceSettingsNetworkScope._(
          endpoint: '$root/${provider == VoiceProvider.breeze ? 'v1/models' : 'models'}',
          method: 'GET', executionBase: executionBase, provider: provider, purpose: '获取语音模型列表',
        );
      case 'preview':
        final voiceId = provider.voiceId(voice, ttsModel);
        if (!safeLabel(voiceId) || (!deepSeek && !safeLabel(ttsModel))) return null;
        if ((provider == VoiceProvider.eleven || provider == VoiceProvider.breeze) &&
            !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(voiceId)) return null;
        final path = switch (provider) {
          VoiceProvider.deepSeek => 'v1/tools/tts',
          VoiceProvider.ali => 'api/v1/services/aigc/multimodal-generation/generation',
          VoiceProvider.volcano => 'api/v3/tts/unidirectional/sse',
          VoiceProvider.miniMax => 'v1/t2a_v2',
          VoiceProvider.eleven || VoiceProvider.breeze => 'v1/text-to-speech/$voiceId?output_format=pcm_24000',
          _ => 'audio/speech',
        };
        return VoiceSettingsNetworkScope._(
          endpoint: '$root/$path', method: 'POST', executionBase: executionBase,
          provider: provider, purpose: '合成固定试听文字', model: deepSeek ? null : ttsModel, voice: voiceId,
        );
      case 'verify':
        if (!provider.canHear || audioBytes == null || audioBytes <= 44 ||
            audioBytes > 8 * 1024 * 1024 ||
            (!deepSeek && !safeLabel(sttModel))) return null;
        final path = switch (provider) {
          VoiceProvider.deepSeek => 'v1/tools/asr',
          VoiceProvider.ali => 'compatible-mode/v1/chat/completions',
          VoiceProvider.volcano => 'api/v3/auc/bigmodel/flash',
          VoiceProvider.eleven => 'v1/speech-to-text',
          _ => 'audio/transcriptions',
        };
        return VoiceSettingsNetworkScope._(
          endpoint: '$root/$path', method: 'POST', executionBase: executionBase,
          provider: provider, purpose: '识别本次生成的试听音频', model: deepSeek ? null : sttModel,
          audioBytes: audioBytes,
        );
    }
  } catch (_) {
    return null;
  }
  return null;
}
