import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:luna/perlica/pocket_local_reminder.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_surface.dart';

/// Configure a one-shot template reminder; independent of chat and model settings.
class PocketLocalReminderScreen extends StatefulWidget {
  const PocketLocalReminderScreen({super.key});

  static const screenKey = Key('perlica_local_reminder_screen');
  static const backKey = Key('perlica_local_reminder_back');
  static const statusKey = Key('perlica_local_reminder_status');
  static const dueKey = Key('perlica_local_reminder_due');
  static const refreshKey = Key('perlica_local_reminder_refresh');
  static const delayKey = Key('perlica_local_reminder_delay');
  static const templateKey = Key('perlica_local_reminder_template');
  static const notifyKey = Key('perlica_local_reminder_notify');
  static const armKey = Key('perlica_local_reminder_arm');
  static const disableKey = Key('perlica_local_reminder_disable');
  static const dismissKey = Key('perlica_local_reminder_dismiss');
  static const confirmKey = Key('perlica_local_reminder_confirm');

  @override
  State<PocketLocalReminderScreen> createState() =>
      _PocketLocalReminderScreenState();
}

class _PocketLocalReminderScreenState extends State<PocketLocalReminderScreen>
    with WidgetsBindingObserver {
  final _service = const PocketLocalReminder();
  final _scroll = ScrollController();

  ModalRoute<dynamic>? _route;
  late bool _foreground;
  bool _routeWasCurrent = false;
  bool _readPending = false;
  bool _readEnqueued = false;
  bool _busy = false;
  bool _writing = false;
  bool _confirming = false;
  int _foregroundEpoch = 0;
  PocketLocalReminderStatus? _status;
  String? _problem;

  int _delay = 4;
  PocketLocalReminderTemplate _template = PocketLocalReminderTemplate.checkIn;
  bool _notify = false;

  bool get _current => _route?.isCurrent ?? true;
  bool get _active => mounted && _foreground && _current;
  bool get _canAct => _active && !_busy && !_confirming;

  bool get _canDraft => switch (_status?.state) {
    PocketLocalReminderState.disabled ||
    PocketLocalReminderState.missed ||
    PocketLocalReminderState.dismissed => true,
    _ => false,
  };

  bool get _rateLimited => _status?.nextAllowedAt?.isAfter(clock.now()) ?? false;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    final current = _current;
    if (current && !_routeWasCurrent && !_confirming) _queueRead();
    _routeWasCurrent = current;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_foreground == resumed) return;
    setState(() {
      _foreground = resumed;
      if (!resumed) _foregroundEpoch++;
    });
    if (resumed) _queueRead();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scroll.dispose();
    super.dispose();
  }

  void _queueRead() {
    _readPending = true;
    _flushRead();
  }

  void _flushRead() {
    if (!_readPending || _readEnqueued || !_canAct) return;
    _readEnqueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readEnqueued = false;
      if (!_readPending || !_canAct) return;
      _readPending = false;
      unawaited(_run(_service.status));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _run(
    Future<PocketLocalReminderStatus> Function() work, {
    bool write = false,
  }) async {
    if (!_canAct) return;
    setState(() {
      _busy = true;
      _writing = write;
      _problem = null;
    });
    final epoch = _foregroundEpoch;
    try {
      final status = await work();
      if (!_active || epoch != _foregroundEpoch) return;
      setState(() {
        _status = status;
        // Choosing a system notification is part of one specific proposal.
        if (write) _notify = false;
      });
    } on PocketLocalReminderException catch (error) {
      if (!_active || epoch != _foregroundEpoch) return;
      setState(() {
        _status = null;
        _problem = _failureText(error.failure, write: write);
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _writing = false;
        });
        _flushRead();
      }
    }
  }

  Future<void> _confirmArm(BuildContext backdropContext) async {
    if (!_canAct || !_canDraft || _rateLimited) return;
    final epoch = _foregroundEpoch;
    final delay = _delay;
    final template = _template;
    final notify = _notify;
    bool approved = false;
    setState(() => _confirming = true);
    try {
      approved = await showLunaGlassPopup<bool>(
        backdropContext,
        builder: (dialogContext) => LunaGlassDialog(
          title: '安排一次本机提醒？',
          confirmLabel: '允许并安排',
          confirmKey: PocketLocalReminderScreen.confirmKey,
          onConfirm: () {
            if (ModalRoute.isCurrentOf(dialogContext) != true) return;
            Navigator.of(dialogContext).pop(
              _foreground && epoch == _foregroundEpoch,
            );
          },
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Text('$delay 小时后（预计）：“${template.text}”'),
              Text(notify ? '系统通知：允许系统在权限可用时发一条。' : '不发系统通知。'),
              const Text('只授权这一次。22:00–07:00 为静默时段；不联网、不读取历史。'),
            ],
          ),
        ),
      ) == true;
    } finally {
      if (mounted) {
        // Returning from our own dialog doesn't require another channel read.
        _routeWasCurrent = _current;
        setState(() => _confirming = false);
      }
    }
    if (!_active || epoch != _foregroundEpoch || !approved || _readPending) {
      _flushRead();
      return;
    }
    await _run(
      () => _service.arm(
        delayHours: delay,
        template: template,
        notify: notify,
        consent: true,
      ),
      write: true,
    );
  }

  String _failureText(PocketLocalReminderFailure failure, {required bool write}) =>
      switch (failure) {
        PocketLocalReminderFailure.unsupported => '此设备暂不支持本机提醒。',
        PocketLocalReminderFailure.rateLimited => '本次未安排：两次提醒须间隔至少 24 小时，且不能在同一当地日期触发。请刷新状态。',
        PocketLocalReminderFailure.busy => '本次未安排：已有计划或提醒。请刷新状态。',
        PocketLocalReminderFailure.invalidArguments => '提醒操作未获确认，请先刷新状态。',
        _ => write
            ? '操作结果未确认。请先刷新状态，不会自动重试。'
            : '提醒状态未确认。请刷新状态。',
      };

  String _statusText(PocketLocalReminderStatus status) => switch (status.state) {
    PocketLocalReminderState.disabled => '已关闭 · 没有提醒计划',
    PocketLocalReminderState.armed => status.dueAt!.isAfter(clock.now())
        ? '已安排 · 未到期'
        : '已到预计时间 · 尚未确认触发',
    PocketLocalReminderState.delivered => '已触发 · 仅保存在本机',
    PocketLocalReminderState.missed => switch (status.reason) {
        PocketLocalReminderMissedReason.expired => '已过期 · 未触发，不会补发',
        PocketLocalReminderMissedReason.quietHours => '静默时段 · 未触发，不会补发',
        PocketLocalReminderMissedReason.rateLimited => '达到频率限制 · 未触发，不会补发',
        _ => '本次未触发 · 不会补发',
      },
    PocketLocalReminderState.dismissed => '已移除本次提醒 · 不会重复',
  };

  String _localTime(BuildContext context, DateTime value) {
    final local = value.toLocal();
    final strings = MaterialLocalizations.of(context);
    final time = strings.formatTimeOfDay(
      TimeOfDay.fromDateTime(local),
      alwaysUse24HourFormat: true,
    );
    return '${strings.formatCompactDate(local)} $time（本机时间）';
  }

  @override
  Widget build(BuildContext context) => LunaSettingsPage(
    screenKey: PocketLocalReminderScreen.screenKey,
    controller: _scroll,
    adaptiveGlass: true,
    header: LunaGlassPageHeader(
      title: '本机提醒',
      backButtonKey: PocketLocalReminderScreen.backKey,
      onBack: () => Navigator.of(context).maybePop(),
    ),
    buildChildren: _buildSettings,
  );

  List<Widget> _buildSettings(BuildContext context) {
    final status = _status;
    final item = status?.item;
    final canAct = _canAct;
    final canEdit = canAct && _canDraft;
    return [
      _section(context, '提醒状态', [
        Semantics(
          liveRegion: true,
          child: _caption(
            context,
            _busy
                ? (_writing ? '正在确认操作结果…' : '正在读取本机状态…')
                : _problem ?? (status == null ? '尚未读取本机状态' : _statusText(status)),
            key: PocketLocalReminderScreen.statusKey,
          ),
        ),
        if (status != null && status.state == PocketLocalReminderState.armed) ...[
          _caption(
            context,
            '预计触发：${_localTime(context, status.dueAt!)}',
            key: PocketLocalReminderScreen.dueKey,
          ),
          _caption(context, '模板：“${status.template!.text}”'),
          if (status.notify)
            _caption(
              context,
              status.notificationAvailable
                  ? '已选择系统通知，触发时仍须有权限。'
                  : '当前不具备通知权限；触发时若仍不可用，不会发系统通知。',
            ),
          LunaSettingsRow(
            rowKey: PocketLocalReminderScreen.disableKey,
            icon: (color) => LunaGlyph.close(size: 18, color: color),
            title: '取消计划并清除本次提醒',
            wrapTitle: true,
            showChevron: false,
            onTap: canAct ? () => _run(_service.disable, write: true) : null,
          ),
        ],
        if (item != null) ...[
          _caption(context, '本机模板：“${item.text}”'),
          _caption(context, '触发时间：${_localTime(context, item.triggeredAt)}'),
          if (status?.notify == true)
            _caption(context, '无法确认系统通知是否显示。'),
          LunaSettingsRow(
            rowKey: PocketLocalReminderScreen.dismissKey,
            icon: (color) => LunaGlyph.trash(size: 18, color: color),
            title: '移除这条提醒',
            showChevron: false,
            onTap: canAct
                ? () => _run(() => _service.dismiss(item.id), write: true)
                : null,
          ),
        ],
        if (status?.nextAllowedAt case final next? when _rateLimited)
          _caption(context, '可再安排的时间：${_localTime(context, next)}'),
        _caption(context, '打开页面、回到前台或手动刷新时更新。'),
        LunaSettingsRow(
          rowKey: PocketLocalReminderScreen.refreshKey,
          icon: (color) => LunaGlyph.refresh(size: 18, color: color),
          title: '刷新状态',
          showChevron: false,
          onTap: canAct ? _queueRead : null,
        ),
      ]),
      if (_canDraft) ...[
        const SizedBox(height: 12),
        _section(context, '安排一次', [
          _caption(context, '多久后提醒'),
          IgnorePointer(
            ignoring: !canEdit,
            child: LunaPrismSegmentedControl<int>(
              key: PocketLocalReminderScreen.delayKey,
              value: _delay,
              segments: [
                for (final hours in PocketLocalReminder.delayChoices)
                  (hours, '$hours 小时'),
              ],
              onChanged: (value) {
                if (_canAct && _canDraft) setState(() => _delay = value);
              },
            ),
          ),
          _caption(context, '提醒模板'),
          IgnorePointer(
            ignoring: !canEdit,
            child: LunaPrismSegmentedControl<PocketLocalReminderTemplate>(
              key: PocketLocalReminderScreen.templateKey,
              value: _template,
              segments: [
                for (final template in PocketLocalReminderTemplate.values)
                  (template, template.label),
              ],
              onChanged: (value) {
                if (_canAct && _canDraft) setState(() => _template = value);
              },
            ),
          ),
          _caption(context, '“${_template.text}”'),
          const LunaGlassCardDivider(),
          LunaSettingsRow(
            icon: (color) => LunaGlyph.bell(size: 18, color: color),
            title: '系统通知（可选）',
            wrapTitle: true,
            showChevron: false,
            onTap: null,
            trailing: LunaPrismSwitch(
              key: PocketLocalReminderScreen.notifyKey,
              semanticLabel: '系统通知（可选）',
              value: _notify,
              onChanged: canEdit
                  ? (value) {
                      if (_canAct && _canDraft) setState(() => _notify = value);
                    }
                  : null,
            ),
          ),
          _caption(
            context,
            status?.notificationAvailable == true
                ? '默认不发；开启后仍以触发时系统权限为准。'
                : '当前系统通知不可用。可自行在系统设置授权；这里不会自动申请。',
          ),
          LunaSettingsRow(
            rowKey: PocketLocalReminderScreen.armKey,
            icon: (color) => LunaGlyph.check(size: 18, color: color),
            title: '核对并安排…',
            onTap: canEdit && !_rateLimited ? () => _confirmArm(context) : null,
          ),
        ]),
      ],
      const SizedBox(height: 12),
      _section(context, '提醒规则', [
        _caption(
          context,
          '这是固定文字的本机提醒，不调用模型、不联网、不读取聊天历史。每次只安排一条，不会重复。',
        ),
        _caption(
          context,
          '22:00–07:00 静默（本机时间）：预计到点若在静默时段，顺延至 07:00。'
          '若实际执行时仍在静默时段，或已晚于预计时间超过 2 小时，则跳过，不补发。',
        ),
        _caption(
          context,
          '触发后至少间隔 24 小时才能再安排，同一当地日期最多触发一次。'
          '系统调度可能延迟或被中止，不保证触发。',
        ),
        _caption(
          context,
          '清空聊天或断开模型不会清除提醒，请在此处取消计划或移除本机提醒。',
        ),
      ]),
    ];
  }

  Widget _caption(BuildContext context, String text, {Key? key}) => Text(
    text,
    key: key,
    style: TextStyle(
      color: LunaBackdropStyle.glassForegroundOf(context).withValues(alpha: .8),
      fontSize: 13,
      height: 1.4,
    ),
  );

  Widget _section(BuildContext context, String title, List<Widget> children) =>
      LunaSurface(
        borderRadius: prism.AppCorner.xl,
        rimIntensity: .62,
        frostStrength: .39,
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Semantics(
              header: true,
              child: Text(
                title,
                style: TextStyle(
                  color: LunaBackdropStyle.glassForegroundOf(context),
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            ...children,
          ],
        ),
      );
}
