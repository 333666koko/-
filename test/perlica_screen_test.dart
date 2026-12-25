import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';

class _FakeTransport implements PerlicaTransport {
  final sent = <String>[];
  @override
  Future<bool> probe(String key) async => true;
  @override
  Future<String> turn(String key, String text) async {
    sent.add(text);
    return switch (text) {
      '状态' => '正式小佩已连接。只读模式。联想已开启。',
      '列表' => '可选目标与偏好（序号仅本次列表有效）：\n1. [目标] 学习Flutter',
      '查看 1' => '[目标] 学习Flutter\n逐步完善界面',
      _ => '收到：$text',
    };
  }

  @override
  void abort() {}
}

Widget _wrap(Widget child) => MaterialApp(theme: buildLunaTheme(), home: child);

void main() {
  testWidgets(
    'pair → verify → accept → authorized selection → chat remains isolated',
    (tester) async {
      final transport = _FakeTransport();
      await tester.pumpWidget(_wrap(PerlicaScreen(transport: transport)));
      expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, 'A' * 32);
      await tester.tap(find.text('探测本机入口'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('刷新状态'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本人确认进入'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('获取列表'));
      await tester.pumpAndSettle();
      expect(find.text('1. 目标 · 学习Flutter'), findsOneWidget);
      await tester.tap(find.text('1. 目标 · 学习Flutter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('接着聊'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '请帮我安排下一步');
      await tester.ensureVisible(find.text('发送'));
      await tester.pumpAndSettle();
      expect(find.text('发送'), findsOneWidget);
      expect(tester.getCenter(find.text('发送')).dy, lessThan(600));
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();
      expect(transport.sent.last, '接着 1 请帮我安排下一步');
      expect(find.textContaining('收到：接着 1'), findsOneWidget);
      expect(find.text('等待本次响应…'), findsNothing);
    },
  );
}
