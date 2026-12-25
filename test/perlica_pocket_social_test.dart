import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PlatformInt64, PlatformInt64Util;
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/screens/luna_group_editor_screen.dart';
import 'package:luna/screens/moments_screen.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/rust_bridge/luna_group_bridge.dart';
import 'package:luna/src/rust/api/moments.dart';
import 'package:luna/src/rust/api/provider_config.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_prism_localizations.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_page_route.dart';

const _other = CharacterCardDto(
  id: 'same-name', name: '佩丽卡', remarkName: '', description: '',
  characterSetting: '', openingStatement: '', chatStyle: '', advancedPrompt: '',
  marks: '', avatarPath: '', isDefault: true, scene: '',
);
const _pocket = PocketRole.registrationCard;

ProviderConfigDto _config({bool keyed = true, String model = 'fixture-social'}) =>
    ProviderConfigDto(
      protocol: ApiProtocol.openAiCompatible,
      baseUrl: 'https://fixture.invalid/v1', primaryModel: model,
      models: const [], hasApiKey: keyed, apiKeyPreview: '',
      contextLength: 262144, contextThreshold: 209715,
      reasoningEffort: ReasoningEffort.off,
    );

class _SocialApi extends Fake implements RustLibApi {
  _SocialApi({this.keyed = true});
  final bool keyed;
  bool failInvite = false;
  final muted = <String>{};
  final invited = <(String, PlatformInt64?)>[];
  List<GroupMemberInput>? members;
  final posts = <MomentDto>[
    const MomentDto(id: 1, author: '', body: '合成评论目标', hasPhoto: false,
      createdMs: 1000, liked: false, comments: []),
  ];

  @override
  String crateApiLunaCoreEngineStatus() => 'fixture;${PocketRole.atomicCapability}';

  @override
  PersonaLibraryDto crateApiProviderConfigLoadPersonaLibrary() =>
      const PersonaLibraryDto(activeCardId: 'same-name', cards: [_other, _pocket]);

  @override
  ProviderConfigDto crateApiProviderConfigLoadProviderConfig({String? cardId}) => _config(keyed: keyed);

  @override
  EndpointValidationDto crateApiProviderConfigNormalizeAndValidateEndpoint({
    required ApiProtocol protocol, required String rawBaseUrl,
  }) => EndpointValidationDto(isValid: true, normalizedBaseUrl: rawBaseUrl,
      modelsEndpoint: '$rawBaseUrl/models', chatEndpoint: '$rawBaseUrl/chat/completions',
      isLoopback: false, errorMessage: '');

  @override
  Future<List<MomentDto>> crateApiMomentsMomentsBefore({PlatformInt64? before}) async =>
      [for (final post in posts) if (!muted.contains(post.author)) post];

  @override
  Future<List<String>> crateApiMomentsMutedMomentAuthors() async => muted.toList();

  @override
  Future<void> crateApiMomentsMuteMomentAuthor({required String cardId, required bool muted}) async {
    if (muted) { this.muted.add(cardId); } else { this.muted.remove(cardId); }
  }

  @override
  Future<MomentDto> crateApiMomentsInviteMomentAuthor({required String cardId, PlatformInt64? post, required int localOffsetMinutes}) async {
    invited.add((cardId, post));
    if (failInvite) throw StateError('synthetic failed invite');
    if (post == null) {
      final result = MomentDto(id: 2, author: cardId, body: '合成动态',
        createdMs: 2000, hasPhoto: false, liked: false, comments: const []);
      posts.insert(0, result);
      return result;
    }
    final index = posts.indexWhere((item) => item.id == post);
    final row = posts[index];
    final result = MomentDto(id: row.id, author: row.author, body: row.body,
        createdMs: row.createdMs, hasPhoto: row.hasPhoto, liked: row.liked,
        comments: [MomentCommentDto(id: 1, author: cardId, body: '合成回复')]);
    posts[index] = result;
    return result;
  }

  @override
  Future<GroupDetailsDto> crateApiGroupChatCreateChatGroup({required String name,
    required String announcement, required List<GroupMemberInput> members}) async {
    this.members = members;
    return GroupDetailsDto(
      group: GroupSummaryDto(groupId: 'synthetic_group', name: name,
        announcement: announcement, userGroupNickname: '', createdAtMs: PlatformInt64Util.from(1),
        updatedAtMs: PlatformInt64Util.from(1), memberCount: members.length),
      members: [for (final member in members) GroupMemberDto(
        cardId: member.cardId, nickname: member.nickname, roleSummary: member.roleSummary,
        joinedAtMs: PlatformInt64Util.from(1))], effectiveUserName: '你',
    );
  }
}

Future<void> _show(WidgetTester tester, _SocialApi api, Widget page) async {
  final old = LunaRustBridge.appearanceConfig.value;
  addTearDown(() => LunaRustBridge.appearanceConfig.value = old);
  LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
  addTearDown(LunaRustBridge.useMockPocketRoleApi(api));
  // The bridge's per-card notifier cache may have been populated by another
  // native mock before this fixture is installed. Publish this fixture's own
  // metadata, just as a native configuration refresh would; the production
  // consent path still independently re-reads the FRB API before dispatch.
  LunaRustBridge.textModelFor(PocketRole.id).value =
      api.crateApiProviderConfigLoadProviderConfig(cardId: PocketRole.id);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  tester.view.physicalSize = const Size(500, 1080);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final resolved = LunaThemeResolver.resolve(
    LunaRustBridge.appearanceConfig.value, platformBrightness: Brightness.light,
  );
  await tester.pumpWidget(MaterialApp(
    localizationsDelegates: lunaLocalizationsDelegates,
    supportedLocales: const [Locale('zh'), Locale('en')],
    theme: resolved.materialTheme,
    builder: (_, inner) => LunaPrismHost(resolved: resolved, child: inner ?? const SizedBox()),
    home: Builder(builder: (context) => Scaffold(body: TextButton(
      onPressed: () => Navigator.of(context).push<Object?>(LunaGlassPageRoute<Object?>(builder: (_) => page)),
      child: const Text('打开合成页面'),
    ))),
  ));
  await _tap(tester, find.text('打开合成页面'));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _invite(WidgetTester tester, {bool comment = false, String name = '小佩'}) async {
  await _tap(tester, comment ? find.byTooltip('更多操作').last : find.byTooltip('发布动态'));
  await _tap(tester, find.text(comment ? '邀请角色评论' : '邀请角色发动态').last);
  await _tap(tester, find.text(name).last);
}

void main() {
  testWidgets('manage native Pocket visibility, cancellation, post and comment', (tester) async {
    final api = _SocialApi();
    await _show(tester, api, const MomentsScreen());
    await _tap(tester, find.byTooltip('发布动态'));
    await _tap(tester, find.text('管理可见角色'));
    await _tap(tester, find.text('隐藏 小佩'));
    expect(api.muted, contains(PocketRole.id));
    await _tap(tester, find.byTooltip('发布动态'));
    await _tap(tester, find.text('管理可见角色'));
    await _tap(tester, find.text('显示 小佩'));
    expect(api.muted, isEmpty);

    await _invite(tester);
    expect(find.textContaining('fixture-social'), findsOneWidget);
    expect(find.textContaining('最近三条动态'), findsOneWidget);
    expect(api.invited, isEmpty);
    await _tap(tester, find.text('取消'));
    expect(api.invited, isEmpty);

    await _invite(tester);
    await _tap(tester, find.text('发送'));
    expect(api.invited, [(PocketRole.id, null)]);
    expect(find.text('合成动态'), findsOneWidget);
    await _invite(tester, comment: true);
    expect(find.textContaining('正文（不含评论或图片）'), findsOneWidget);
    await _tap(tester, find.text('发送'));
    expect(api.invited.length, 2);
    expect(api.invited.last.$1, PocketRole.id);
    expect(api.invited.last.$2, 1);
    expect(find.textContaining('合成回复'), findsOneWidget);
  });

  testWidgets('unkeyed Pocket does not send and same-name ordinary card uses original invite', (tester) async {
    final api = _SocialApi(keyed: false);
    await _show(tester, api, const MomentsScreen());
    await _invite(tester);
    expect(find.text('小佩社交模型未配置'), findsOneWidget);
    await _tap(tester, find.text('取消'));
    expect(api.invited, isEmpty);
    await _invite(tester, name: '佩丽卡');
    expect(api.invited, [('same-name', null)]);
    expect(find.text('允许小佩社交回复？'), findsNothing);
  });

  testWidgets('changed model while consent dialog is open cannot send', (tester) async {
    final api = _SocialApi();
    await _show(tester, api, const MomentsScreen());
    await _invite(tester);
    LunaRustBridge.textModelFor(PocketRole.id).value = _config(model: 'changed');
    await _tap(tester, find.text('发送'));
    expect(api.invited, isEmpty);
  });

  testWidgets('a native invitation failure does not fabricate or repeat a post', (tester) async {
    final api = _SocialApi()..failInvite = true;
    await _show(tester, api, const MomentsScreen());
    await _invite(tester);
    await _tap(tester, find.text('发送'));
    expect(api.invited, [(PocketRole.id, null)]);
    expect(find.text('合成动态'), findsNothing);
    expect(find.text('合成评论目标'), findsOneWidget);
  });

  testWidgets('unconfigured native Pocket can be selected in group creation', (tester) async {
    final api = _SocialApi(keyed: false);
    await _show(tester, api, const LunaGroupEditorScreen.create());
    await _tap(tester, find.byKey(LunaGroupEditorScreen.roleKey(PocketRole.id)));
    await _tap(tester, find.byKey(LunaGroupEditorScreen.roleKey('same-name')));
    await _tap(tester, find.byKey(LunaGroupEditorScreen.confirmKey));
    expect(api.members?.map((member) => member.cardId), containsAll([PocketRole.id, 'same-name']));
    expect(api.invited, isEmpty);
  });
}
