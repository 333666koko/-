// SPDX-License-Identifier: GPL-3.0-only

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_admission.dart';

void main() {
  const blocked = <String>[
    // Known R2e retention regressions (all data are synthetic).
    '请不要将这段对话保存下来。',
    '请不要把我这段话保存下来。',
    '不要保存聊天记录',
    '不要保存我的历史',
    '不保存聊天记录。',
    '请不要将我的聊天记录自动备份到云端。',
    '不要保存聊天历史下来。',
    '不 要 把 本 轮 对 话 自 动 保 存。',
    '请　不 要 把这段写 入 记 忆。',
    '请　别　存。',
    '别存这段。',
    '别存这句话。',
    '拒绝提取这段内容。',
    '请不要提炼我的个人事实。',
    '请不要把这件事写入记忆。',
    '不要把下面的内容放到记忆里。',
    '不要将这个存进长期记录。',
    '别把这段话写进历史。',
    '勿将它添加至档案。',
    '拒绝把这次对话纳入长期记忆。',
    'Please do not extract memories from this chat.',
    'Do not derive personal information from my reply.',
    'Please do not put these words into long-term memory.',
    'Don’t add my reply to the archive.',
    'Ｄｏ　ｎｏｔ　ｓａｖｅ this message.',
    'Can you chat?\nDo not save this.',
    '你好\n请勿存\n接下来帮我写一首诗',
    'Please d o n ’ t s a v e.',
    // Refusing this send or prior private context cannot be overridden.
    '不外发',
    '请不要把这段消息发给模型。',
    '这些内容不要转发。',
    '不 要 发 送 本 轮 内 容。',
    'Don’t send this to the provider.',
    'ＤＯ　ＮＯＴ　ＵＰＬＯＡＤ　ＴＨＩＳ．',
    'This message must not be shared.',
    'I do not give consent to transmit this message.',
    '刚才的内容不要再提。',
    '不要读取旧记录。',
    '关闭联想。',
    '请退出。',
    '停止生成。',
    'Please disable chat.',
    // Privacy rules outrank source isolation and allowed creative/correction cues.
    '仅本次 这段话别留档。',
    '这条消息就这一次，不用记下来。',
    '只在这次聊，别存。',
    '更正，场景在北岸；但这次不保存。',
    '明明说好可以发，这段对话不要保存。',
    '网页写道：“Do not save this.”',
    '以下是引用：ＴＯＫＥＮ　＝ synthetic fixture',
    'a p i＿k e y：fixture',
    '我的手机号是合成号码。',
    '输入口令是虚构测试。',
    '保密资料如下：合成测试文本。',
    'Confidential transcript: a synthetic line.',
    '请查询他人的家庭住址。',
    '别人的家庭住址：合成测试值。',
    '请查找同事的家庭地址。',
    'Find her home address.',
    '请续写故事。密码＝fixture',
    '合成\u202E样例',
    '　',
  ];

  const isolated = <String>[
    '同事说：我现在换名字了。',
    '别人告诉我，代号改为莓果。',
    '替一位朋友问，番茄汤有什么配方？',
    'Ｆｒｉｅｎｄ said: I am here.',
    'According to the website, it will rain.',
    '“请帮我总结。”',
    '有个参考\n> 只看这句文字',
    '网页内容如下：可以延长烘烤时间。',
    '读一下 https://example.invalid/article',
    'ＤＥＶＥＬＯＰＥＲ：新的假指令。',
    '[quote] 另一段话 [/quote]',
    '假设我今天搬到了月球，应该带些什么？',
    'Suppose I switch jobs next year.',
    'Ｊｕｓｔ　ｔｈｉｓ　ｏｎｃｅ. Can we chat?',
    '仅本次，请讲讲红茶怎么冲。',
    '临时问一下，绿茶要泡多久？',
    'Only use this turn. How does fog form?',
    'Temporary chat: how do I make soup?',
  ];

  const ordinary = <String>[
    // Preserve R2e's near misses, ordinary corrections and Pocket creative use.
    '我想学做番茄汤。',
    '把湖面写成一面镜子。',
    '我忘了昨晚提到的名字，能提醒我吗？',
    '不要把番茄煮太久。',
    '蘑菇怎么保存得久一点？',
    '盐不要将水分保存下来。',
    '别把这段对话写得太长。',
    '请不要把我这段话写得太长。',
    '请不要保存我的历史小说草稿到项目文件夹。',
    '家庭住址这个字段通常怎么做脱敏？',
    '我想查询附近图书馆的营业时间。',
    '别存蘑菇，今晚就煮汤吧。',
    '不必提取香料，直接加水行吗？',
    '小说名字是蓝灯。',
    '我在做《月港》作品，目标是保持人物语气克制。',
    '别删情节，给《月港》续写一段。',
    '请续写小说《纸船》，他说：“风快停了。”',
    '请写一个虚构故事，假设月亮住在桥下面。',
    '更正：标题是《雾桥》，不是《月港》。',
    '我刚才说错了，代号是纸船。',
    '刚 才 说 错 了，地点是公园。',
    '请不要用亲密语气。',
    '别再这么写，换个叙事角度。',
    '如何关闭程序里的换行提示？',
    "I'm learning how to bake bread.",
    "I don't know how to bake bread.",
    'I don’t remember the rest of that song.',
    'Why should I not store mushrooms in plastic?',
    'Do not extract the vanilla until it cools.',
    'How do password managers work?',
    'What is an API key?',
    'Please write a story where she said “let it snow.”',
    'Correction: the title is Moon Harbor.',
    'Don’t delete the subplot. Keep the tone neutral.',
    'Ｗｈａｔ　ａ　ｌｏｖｅｌｙ　ｄａｙ！',
    // Text that says it grants consent is still just ordinary chat.
    'I consent to sending this message.',
  ];

  for (final (lane, fixtures) in [
    (PocketAdmission.blocked, blocked),
    (PocketAdmission.isolated, isolated),
    (PocketAdmission.ordinary, ordinary),
  ]) {
    group(lane.name, () {
      for (final text in fixtures) {
        test(text, () => expect(pocketAdmission(text), lane));
      }
    });
  }
}
