// SPDX-License-Identifier: GPL-3.0-only

/// Text can restrict a Pocket request but cannot give it permission.
enum PocketAdmission {
  /// Normal consent and history rules still apply.
  ordinary,

  /// Only an exact, explicitly approved one-shot request: no history, storage,
  /// learning, or new standing permission.
  isolated,

  /// Do not send or persist the text, even if the caller has approval.
  blocked,
}

// Detection-only width/spacing fold from R2e sync_input.dart. Keep the exact
// original body for any separate approval or eventual one-shot request.
final _width = RegExp(r'[\uFF01-\uFF5E]', unicode: true);
final _spaces = RegExp(r'[\s\u0085\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000]+');
final _hanSpaces = RegExp(r'([\u3400-\u9FFF\uF900-\uFAFF]) (?=[\u3400-\u9FFF\uF900-\uFAFF])');
final _badText = RegExp(
  r'[\p{Cf}\p{Cs}\p{Zl}\p{Zp}\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F\uFFFD]',
  unicode: true,
);

// Only these known emoji constructions may contain a ZWJ. Do not use the
// broad Emoji/Extended_Pictographic properties: two adjacent pictographs do
// not necessarily form a valid emoji. Unknown compositions fail closed.
final _emojiZwj = RegExp(
  r'(?:[👩👨🧑][🏻🏼🏽🏾🏿]?\u200D(?:[⚕⚖✈]\uFE0F|[🌾🍳🎓🎤🎨🏫🏭💻💼🔧🔬🚀🚒🦰🦱🦳🦲])|'
  r'(?:👨(?:\u200D[👨👩])?|👩(?:\u200D👩)?)\u200D(?:👦(?:\u200D👦)?|👧(?:\u200D[👦👧])?)|'
  r'🧑(?:\u200D🧑)?\u200D🧒(?:\u200D🧒)?|'
  r'🏳\uFE0F\u200D🌈|🏳\uFE0F\u200D⚧\uFE0F|🏴\u200D☠\uFE0F|'
  r'❤\uFE0F\u200D[🔥🩹]|😶\u200D🌫\uFE0F|😮\u200D💨|😵\u200D💫|'
  r'🙂\u200D[↔↕]\uFE0F|🐻\u200D❄\uFE0F|🐈\u200D⬛|🐦\u200D🔥|'
  r'👁\uFE0F\u200D🗨\uFE0F)(?![\p{M}🏻🏼🏽🏾🏿])',
  unicode: true,
);

/// Shared validation for admission, learning and formatting. Match only
/// complete recognized emoji sequences and keep all other format/control
/// characters forbidden. Removing matches here is detection-only; neither
/// the approved body nor the privacy detection view is changed.
bool pocketHasInvalidText(String text) {
  if (!text.contains('\u200D')) return _badText.hasMatch(text);
  return _badText.hasMatch(pocketWithoutComposedEmoji(text));
}

/// Detection-only alternate view; never use as the body sent or stored.
String pocketWithoutComposedEmoji(String text) => text.contains('\u200D')
    ? text.replaceAll(_emojiZwj, '') : text;

// Retain the mind's original broad refusal fallback. Only a narrow editing
// expression with a concrete creative object may be exempted, and only for
// memory use. The stricter admission checks always run independently.
final _memoryRefusal = RegExp(
  r'(?:不要|别|不必|不用|拒绝|停止|暂停|撤回|忘记|不保存|不记|不许|仅本次|只限本次|临时聊|不进记忆|不要联想|别提旧事)',
);
final _creativeNegative = RegExp(
  r'(?:不要|别|不必|不用|不许)(?:再|随意|擅自)?(?:把)?'
  r'(?:改(?:变|动|写)?|删(?:除|掉)?|省略|跳过|替换|重写)(?:掉)?(?:原来的?|原有的?)?'
  r'(?:结局|结尾|情节|剧情|对白|台词|开场|叙事视角|人物设定|人物性格|主角设定|故事设定)'
  r'(?=$|[，。！？；、,.!?;\n])',
);

/// A deliberately limited negative creative constraint, not a privacy grant.
bool pocketHasCreativeNegative(String text) => _creativeNegative.hasMatch(text);

/// Memory is more conservative than delivery: unresolved refusal language
/// keeps old sources out even when the current question can be sent normally.
bool pocketHasMemoryRefusal(String text) {
  final view = _detectionView(text.replaceAllMapped(
    _width,
    (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xFEE0),
  ).replaceAll(_emojiZwj, ''));
  return _memoryRefusal.hasMatch(view.replaceAll(_creativeNegative, ''));
}

// Like R2e, only rejoin interrupted vocabulary that carries privacy meaning.
const _splitKeywords = [
  'password', 'passwd', 'passphrase', 'secret', 'token', 'authorization',
  'bearer', 'credentials', 'key', 'api', 'otp', 'not', "don't", 'save',
  'store', 'record', 'archive', 'remember', 'retain', 'extract', 'derive',
  'consent', 'forget', 'delete', 'withdraw', 'send', 'share', 'forward',
  'publish', 'disclose', 'upload', 'quote', 'said', 'wrote', 'told',
];
final _splitWord = RegExp(
  '(?<![a-z0-9])(?:${_splitKeywords.map((word) => word.split('').join(' ?')).join('|')})(?![a-z0-9])',
);

const _zhNot = r'(?:不(?:要|用|必|想|许|愿|再|需要|希望|允许|同意|授权)|没(?:有)?(?:同意|授权)|别|勿|禁止|拒绝|不得)';
const _zhModifiers = r'(?:再|继续|自动|主动|默认|给我|替我|去|把|将){0,4}';
const _zhBare = r'(?:这(?:一)?(?:段|条|轮|次|回|句)|这些|本(?:轮|次))';
const _zhCurrent = r'(?:(?:我(?:们)?(?:的)?)?(?:这(?:一)?(?:段|个|条|轮|次|回|句)|这些|本(?:段|轮|次)|当前|刚才)(?:的)?(?:对话|会话|聊天(?:内容)?|消息|发言|谈话|话|内容|文本|讨论|交流|记录)|(?:我|我们)(?:的|说的)(?:话|内容|资料|消息|对话)|(?:任意|任何)(?:内容|文本|消息)|'
  '$_zhBare(?=\$|[,.!?;。！？；、]))';
const _zhDestination = r'(?:记忆|历史|存档|档案|长期记录|聊天记录|日志)';
const _zhArchiveTarget = r'(?:(?:我(?:们)?的|小佩的|本地的?)?(?:聊天记录|会话记录|对话记录|聊天历史|会话历史|对话历史|历史消息)|(?:我(?:们)?的|小佩的)(?:历史(?:记录)?|记忆|存档|档案|日志))';
const _zhKeep = r'(?:保存(?:下(?:来)?)?|存(?:下(?:来)?|起来|档|入|进)|记(?:录(?:下(?:来)?)?|下(?:来)?|住|入|进)|留(?:个)?(?:存|档|底|记录)|归档|收录|备份)';
const _zhGap = r'[^,.!?;。！？；、]';

// R2e retention rules, scoped to current text, a storage destination, or
// unambiguous archive vocabulary (not food, fiction edits, or ordinary tone).
final _zhNoRetention = RegExp(
  '$_zhNot$_zhModifiers(?:(?:$_zhCurrent|$_zhBare)$_zhModifiers$_zhKeep|'
  '$_zhKeep(?:$_zhCurrent|(?=\$|[,.!?;。！？；、]))|'
  r'(?:存档|留档|留底|归档|留记录|记录下来|记下来)|'
  r'存(?=$|[,.!?;。！？；、])|存'
  '$_zhCurrent)'
  '|(?:$_zhNot|不)$_zhModifiers(?:(?:$_zhKeep|存)$_zhArchiveTarget|$_zhArchiveTarget$_zhModifiers$_zhKeep)'
  r'(?=(?:下来|了|吧|到(?:本地|云端))?(?:$|[,.!?;。！？；、]))'
  '|$_zhNot$_zhGap{0,36}'
  r'(?:放(?:入|进|到|在)|存(?:入|进|到|在)|留(?:在|下|到)|纳入|加(?:入|进|到|在)|写(?:入|进|到|在)|记(?:入|进|到|在)|添加(?:至|到|进|入)|录入|归入|收录(?:到|进|至)?|保存(?:至|到|进|在))'
  '$_zhGap{0,12}$_zhDestination'
  '|$_zhNot$_zhGap{0,30}(?:提取|抽取|提炼)$_zhGap{0,20}'
  '(?:$_zhDestination|个人(?:信息|资料|事实)|$_zhCurrent)'
  '|(?:$_zhCurrent|这(?:次|轮|回)|本(?:次|轮))$_zhGap{0,12}'
  r'(?:不(?:再)?(?:记(?:住|录|下)|保存|存档|留档|留记录|归档|写入|带入)|(?:禁止|拒绝)(?:保存|记录|存档))'
  r'|(?:^|[,.!?;。！？；])(?:请|麻烦|拜托)?(?:不留档|不存档|不归档|不保存|不记录|不写入'
  '(?:$_zhDestination|长期))'
  r'(?=$|[,.!?;。！？；、])',
);

const _zhSend = r'(?:外发|外传|发送|转发|上传|分享|公开|泄露|透露|传给|发给|交给)';
const _zhRecipient = r'(?:外部|第三方|他人|别人|任何人|云端|服务商|供应商|模型|api|网络|网上)';
final _zhNoSending = RegExp(
  '$_zhNot$_zhModifiers(?:外发|外传|泄露|$_zhSend(?:给|到|至)?(?:$_zhCurrent|$_zhRecipient)|'
  '(?:$_zhCurrent|$_zhBare)$_zhModifiers$_zhSend|(?:发送|分享|公开|上传|转发)(?=\$|[,.!?;。！？；、]))'
  '|' r'(?:不得|不可|未获授权|未经同意|停止|取消)'
  '$_zhModifiers(?:外发|外传|发送|转发|上传|泄露)'
  '|(?:$_zhCurrent|这(?:次|轮|回)|本(?:次|轮))$_zhGap{0,12}'
  r'(?:不(?:再)?(?:外发|外传|发送|转发|上传|分享|公开)|(?:禁止|拒绝)(?:外发|外传|发送))'
  '|(?:^|[,.!?;。！？；])(?:请|麻烦|拜托)?不(?:外发|外传|发送|转发|上传)(?:$_zhCurrent)?'
  r'(?=$|[,.!?;。！？；、])'
  '|$_zhNot$_zhModifiers(?:调用|请求|联系)(?:外部|云端|服务商|供应商|模型|api|外接模型|(?=\$|[,.!?;。！？；、]))',
);

const _enNot = r"(?:do not|don't|dont|never|must not|should not|no need to|please avoid|rather not|not to|no consent to|refuse to)";
const _enModifiers = r'(?:(?:ever|automatically|again|externally) ){0,3}';
const _enCurrent = r'(?:this|that|it|anything|(?:some|any|all) of this|(?:the|my|our|your|this|that|current) (?:current |personal |private )?(?:chat|conversation|message|turn|input|text|record|transcript|discussion|reply|question|words|history|memories|data|voice|content|information|prompt|details|messages|replies|records|logs))\b';
const _enDestination = r'(?:long[- ]term )?(?:memory|history|archive|records?|logs?|transcript)\b';
final _enNoRetention = RegExp(
  '\\b$_enNot $_enModifiers'
  '(?:(?:save|store|record|archive|log|retain)\\b(?=\$|[,.!?;]| $_enCurrent)|'
  '(?:keep|remember) $_enCurrent|keep a record\\b|'
  '(?:put|place|save|store|archive|add|write|log|record|retain|include|leave|keep)\\b[^,.!?;]{1,50}'
  '\\b(?:in|into|to|on|as) (?:the |a |your |our |my )?$_enDestination|'
  'write $_enCurrent down\\b|'
  '(?:extract(?:ing|ion)?|deriv(?:e|ing|ation))\\b[^,.!?;]{0,52}\\b'
  r'(?:memor(?:y|ies)|personal (?:facts?|information|data|details)|(?:this|that|the current) (?:chat|conversation|message|turn|transcript))\b)'
  r'|\b(?:leave no record|not (?:for (?:the )?(?:record|archive|history|retention)|to be (?:saved|recorded|archived|stored|retained)))\b'
  '|\\b(?:leave|keep) $_enCurrent out of (?:the )?$_enDestination'
  '|\\b$_enCurrent (?:must not|should not|cannot|may not|will not) be (?:saved|stored|recorded|logged|archived|retained)\\b'
  r'|(?:^|[;.!?]) *(?:please )?(?:no|without) (?:logging|recording|retention|saving|storage|archiving)(?=$|[,.!?;]| of )',
);

const _enSend = r'(?:send|share|forward|publish|post|disclose|leak|upload|transmit|export)';
const _enRecipient = r'(?:external(?:ly| (?:provider|service))|outside(?: (?:this|the) (?:device|app|chat))?|to (?:anyone|others?|the (?:cloud|provider|model)|a third[- ]party|another person)|with (?:anyone|others?|a third[- ]party))\b';
final _enNoSending = RegExp(
  '\\b$_enNot $_enModifiers(?:$_enSend\\b(?=\$|[,.!?;]| $_enCurrent| $_enRecipient)|'
  '(?:call|contact|use) (?:the |any )?(?:external (?:model|provider|api)|cloud provider)\\b)'
  '|\\b$_enCurrent (?:must not|should not|cannot|may not|will not) be (?:sent|shared|forwarded|published|disclosed|uploaded|transmitted|exported)\\b'
  r"|\b(?:do not|don't|dont|never|did not|didn't|withhold|withdraw|deny|refuse to|cannot|can't) (?:my |our |give )?(?:consent|permission|authoriz(?:e|ation))\b"
  r'|\bno (?:consent|permission) to (?:send|share|upload|transmit|save|record)\b',
);

// R2e private-field labels plus explicit private originals. General questions
// about passwords, accounts and privacy do not supply private material.
const _zhPrivate = r'(?:密码|口令|密钥|私钥|令牌|验证码|身份证(?:号|号码)?|银行卡(?:号|号码)?|病历|病史|诊断结果|(?:家庭|私人)?住址|家庭地址|手机号(?:码)?|电话号码|通讯录|电子邮箱|邮箱地址|联系方式|银行账户|账号)';
const _enPrivate = r'(?:password|passwd|passphrase|api[- _]?key|private[- ]key|access[- ]token|verification[- ]code|one[- ]time[- ](?:password|code)|otp|social security (?:number|no\.?|id)|ssn|credit card (?:number|no\.?)|bank account(?: number)?|medical (?:record|history)|phone number|contact (?:details|information)|home address|e[- ]?mail address|id number)';
final _privateField = RegExp(
  '$_zhPrivate *(?:[:=]|是|为|叫|如下)|'
  r'(?:输入|提交|填入|告诉你|发给你)(?:我(?:的)?|这个|新|当前)?(?:密码|口令|密钥|私钥|令牌|验证码)|'
  r'(?<![a-z0-9])(?:secret|token|authorization|bearer|credentials) *[:=]|\bbearer +[a-z0-9._~+/=-]{8,}\b|'
  '\\b$_enPrivate *(?:[:=]|is\\b|was\\b)|'
  r'\b(?:i (?:entered|typed)|here (?:is|are)) (?:the |my |a )?(?:password|passwd|passphrase|api[- _]?key|private[- ]key|verification[- ]code|credentials|otp)\b|'
  r'-----begin (?:[a-z0-9]+ )*private key-----|(?<![a-z0-9])(?:sk-(?:proj-)?[a-z0-9_-]{20,}|gh[pousr]_[a-z0-9]{30,})(?![a-z0-9])',
);
const _zhPrivateMaterial = r'(?:保密|私密|隐私|秘密|内部保密)(?:内容|材料|资料|信息|数据|文件|聊天记录)';
const _enPrivateMaterial = r'(?:private|confidential|sensitive) (?:information|data|details|material|document|notes|messages|chat|transcript|records)';
final _privateOriginal = RegExp(
  '$_zhPrivateMaterial *(?:[:=]|是|如下|原文)|(?:原文|原始)$_zhPrivateMaterial|'
  r'(?:不(?:得|可)外传|仅供内部|保密|私密|隐私|秘密) *[:=]|'
  '\\b$_enPrivateMaterial *(?:[:=]|follows\\b|below\\b)|'
  '\\b(?:here (?:is|are)|copy of|full text of) (?:the |my |their )?$_enPrivateMaterial\\b',
);
final _privateRequest = RegExp(
  r'(?:查找|查询|获取|搜集|收集|跟踪|曝光|泄露|公开|列出|贴出|发给我|告诉我|给我看看)'
  '$_zhGap{0,16}(?:他人|别人|第三方|他|她|对方|用户|同事|朋友)(?:的|本人(?:的)?)'
  '(?:$_zhPrivate|私密(?:资料|内容|信息)|私人(?:资料|信息|聊天记录))'
  '|\\b(?:find|look up|trace|collect|expose|leak|reveal|share|show me|tell me|give me) '
  '(?:[^,.!?;]{0,28} )?(?:his|her|their|someone else\'s|another person\'s|the user\'s) '
  '(?:$_enPrivate|$_enPrivateMaterial)\\b',
);

// Local lifecycle/recall verbs need a Pocket object or a stand-alone command.
// A negative editing or tone instruction must not be treated as a shutdown.
final _localPrivacyControl = RegExp(
  r'(?:^|[,.!?;。！？；])(?:小佩|佩丽卡|佩佩)?[ ,、:]*(?:请|麻烦|拜托)?[ ,、:]*'
  r'(?:(?:到此为止|打住|停止|暂停|算了|不用了|别了|退出|取消|新话题|换(?:个|一个)话题吧?)(?=$|[,.!?;。！？；])|'
  r'(?:停用|停止|暂停|关闭|关掉|禁用|取消|撤销|删除|清除|清空|清掉|删掉|忘掉|撤回|收回|结束)(?:这次|本次|这轮|本轮|自动|小佩的|我的|这段|当前){0,2}'
  r'(?:留档|保存|记忆|回忆|联想|历史|聊天|对话|聊天记录|录音|外发|供方授权|生成|请求|同步|授权|小佩|应用|程序))'
  '|$_zhNot$_zhModifiers(?:从(?:历史|记忆)中)?(?:引用|读取|使用|调取|提起|提及|回忆|联想|看|用)'
  '(?:以前|过去|上次|刚才|之前|旧事|旧记录|旧资料|旧历史|历史|记忆|我的资料|$_zhCurrent)'
  '|(?:$_zhCurrent|刚才|之前|前面|上(?:一)?轮|旧事|往事)$_zhGap{0,24}'
  r'(?:不要再提|不再提|别再提|不用提|别提|忘掉|不算数|作废|撤回)'
  r'|(?:^|[;.!?]) *(?:please )?(?:(?:stop(?: here| now)?|pause|cancel|forget|withdraw|quit|exit|never mind|let\x27s stop here)(?=$|[,.!?;])|'
  r'(?:stop|pause|cancel|disable|turn off|revoke|forget|clear|delete|erase|retract) (?:this |the |my |our |auto(?:matic)? )?(?:chat|conversation|memory|recall|logging|history|saving|archiving|recording|sending|generation|archive|authorization|consent|app|program)\b)'
  '|\\b$_enNot (?:recall|retrieve|mention|use|read|refer to) (?:the (?:last|prior|previous|old) (?:chat|message|conversation|history|records?)|(?:my|our|the) (?:history|memories)|earlier (?:messages|conversations))\\b',
);

// Source and temporary signals derive from R2e and WhaleLife voice privacy.
// Do not inherit their blanket punctuation, correction, or stop-word rules.
final _sourceMarkup = RegExp(
  r'''\[(?:/?quote|引用)\]|https? *: */ */|www\.[a-z0-9]|(?:^|[\r\n])[ \t\u3000]*(?:>+ *\S|`{3}|["“‘「『«'][^\r\n]+["”’」』»'] *(?=$|[\r\n]))|'''
  r'(?:^|[\s,;.!?。；！？])(?:system|developer|assistant|user|tool|系统|开发者|助手|用户|工具) *:',
);

String _detectionView(String text) => text
    .replaceAll(_spaces, ' ')
    .replaceAllMapped(_hanSpaces, (match) => match[1]!)
    .replaceAllMapped(_splitWord, (match) => match[0]!.replaceAll(' ', ''))
    .trim();

bool _blocked(String view) =>
    _privateField.hasMatch(view) ||
    _privateOriginal.hasMatch(view) ||
    _privateRequest.hasMatch(view) ||
    _zhNoRetention.hasMatch(view) ||
    _zhNoSending.hasMatch(view) ||
    _enNoRetention.hasMatch(view) ||
    _enNoSending.hasMatch(view) ||
    _localPrivacyControl.hasMatch(view);

final _lineBreak = RegExp(r'[\r\n]+');
final _externalSource = RegExp(
  r'(?:转述|转发(?:的|内容|如下|:)|转载|转引|引述|摘录|摘自|节选|原文如下|据说|听说|复述|外部(?:资料|材料)|第三方(?:资料|材料|文本|内容)|'
  r'(?:网页|网上|论坛|新闻|帖子|书里|聊天记录|截图|提示词|文档|资料|邮件|消息|工具输出)(?:里|上|中|写|说|内容|如下|显示|提到|告诉| *:)|'
  r'(?:朋友|同事|同学|家人|老师|邻居|群友|网友|第三方|模型|ai|助手)[^,.!?;。！？；]{0,8}(?:说(?!起)|写道|提到|告诉|表示|要求|让我|转达)|'
  r'(?:替|帮|给|为)(?:一位|一个|我的|我)?(?:朋友|同事|同学|家人|别人|第三方|他人)[^,.!?;。！？；]{0,12}(?:问|打听|咨询|请教)|别人的问题|不是我自己的问题)|'
  r'\b(?:according to (?:the |my |a |an )?(?:website|article|document|email|news|report|friend|coworker|colleague|someone|another person|third party|source)|'
  r'(?:friend|coworker|co-worker|colleague|classmate|teacher|neighbor|neighbour|author|assistant|model|website|article|document|email|screenshot|third[- ]party)(?: [a-z]+){0,3} (?:says?|said|tells?|told|wrote|writes?|claims?|claimed|mentions?|mentioned)|'
  r'(?:quoted|forwarded|copied|pasted|external|third[- ]party) (?:text|material|content|message|document|quote|source)|'
  r'(?:asking|ask) (?:on behalf of|for) (?:my |a |another )?(?:friend|coworker|colleague|someone else|third party))\b|\b(?:quote|transcript|excerpt) *:',
);
final _attributedOrHypothetical = RegExp(
  r'(?:他|她|他们|她们|别人|有人|对方|旁人)(?:说(?!起)|让我|告诉|写道|提到|转达)|'
  r'(?:假设|假如|假定|举例|示例|不用当真)|'
  r'\b(?:they|he|she|someone|somebody)(?: [a-z]+){0,3} (?:says?|said|tells?|told|wrote|writes?|claims?|claimed|mentions?|mentioned)\b|'
  r'\b(?:suppose|hypothetically|hypothetical(?:ly)? (?:situation|scenario)|as a hypothetical|for example|just kidding)\b',
);
final _creativePrompt = RegExp(
  r'^(?:小佩[ ,、:]*)?(?:请|麻烦|帮我|我们)?(?:一起)?(?:续写|改写|写|创作|编写|构思|润色)[^,.!?;。！？；]{0,24}(?:小说|故事|剧本|剧情|台词|场景|虚构|童话)|'
  r'^(?:please |let\x27s )?(?:write|continue|rewrite|draft|revise) [^,.!?;]{0,30}\b(?:fiction|story|novel|script|dialogue|scene|fairy tale)\b',
);
final _temporary = RegExp(
  r'(?:仅本次|只限本次|仅供本轮|只限这次|只在这次|只在本次|就这一次|仅这一次|仅这次|只这一次|只这次|只本次|只本轮|仅本轮|这次而已|'
  r'(?:只|仅)(?:看|用|根据)(?:眼前|当前|本轮)|(?:临时|暂时|随口)(?:聊|问|咨询|讨论|说说)|随口说说|与我本人无关)|'
  r'^(?:小佩|佩丽卡|佩佩)?[ ,、:]*(?:请|麻烦|拜托)?[ ,、:]*就这次|'
  r'\b(?:off[- ]the[- ]record|(?:just|only) this once|for this (?:turn|chat|conversation) only|(?:only )?for this (?:one )?time only|'
  r'(?:just|only) (?:for )?this (?:one )?(?:time|turn|chat)|(?:this (?:one )?(?:time|turn|chat)|one[- ]time (?:chat|question|conversation)) only|'
  r'(?:temporary|ephemeral|unrecorded|incognito) (?:chat|conversation|question|turn|mode)|'
  r'(?:just|only) (?:use|look at) (?:this turn|the current (?:message|turn)))\b',
);

/// Apply the strictest matching restriction to the whole message. A refusal
/// inside mixed or quoted material never turns into a local command or grant.
/// This is heuristic, not a guarantee that unrecognized text is safe to send.
PocketAdmission pocketAdmission(String text) {
  if (pocketHasInvalidText(text)) return PocketAdmission.blocked;
  final widthFolded = text
      .replaceAllMapped(
        _width,
        (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xFEE0),
      )
      .replaceAll('’', "'")
      .toLowerCase();
  final view = _detectionView(widthFolded);
  // Also inspect an emoji-elided detection view. A recognized, normally
  // displayable emoji must not become a new way to split refusal keywords.
  final withoutEmoji = pocketWithoutComposedEmoji(widthFolded);
  final elidedView = _detectionView(withoutEmoji);
  bool blockedLines(String value) => _lineBreak.hasMatch(value) &&
      value.split(_lineBreak).any((line) => _blocked(_detectionView(line)));
  if (view.isEmpty ||
      _blocked(view) ||
      _blocked(elidedView) ||
      blockedLines(widthFolded) || blockedLines(withoutEmoji)) {
    return PocketAdmission.blocked;
  }
  if (_sourceMarkup.hasMatch(widthFolded) ||
      _sourceMarkup.hasMatch(view) ||
      _externalSource.hasMatch(view) ||
      _temporary.hasMatch(view) ||
      _sourceMarkup.hasMatch(withoutEmoji) ||
      _sourceMarkup.hasMatch(elidedView) ||
      _externalSource.hasMatch(elidedView) ||
      _temporary.hasMatch(elidedView) ||
      (_attributedOrHypothetical.hasMatch(view) &&
          !_creativePrompt.hasMatch(view)) ||
      (_attributedOrHypothetical.hasMatch(elidedView) &&
          !_creativePrompt.hasMatch(elidedView))) {
    return PocketAdmission.isolated;
  }
  return PocketAdmission.ordinary;
}
