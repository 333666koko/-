import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' as services
    show Clipboard, SmartDashesType, SmartQuotesType, TextInputFormatter;

import 'package:luna/perlica/pocket_backup.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_endpoint.dart';
import 'package:luna/perlica/pocket_local_reminder.dart';
import 'package:luna/perlica/pocket_local_reminder_screen.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_private_draft.dart';
import 'package:luna/screens/model_config_controls.dart';
import 'package:luna/theme/luna_prism.dart' as prism;
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_action_capsule.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_destructive_confirmation.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';
import 'package:luna/widgets/luna_icons.dart';
import 'package:luna/widgets/luna_page_route.dart';
import 'package:luna/widgets/luna_surface.dart';
import 'package:luna/widgets/luna_text_menu.dart';

/// Independently configures 小佩's OpenAI-compatible provider in Luna.
/// Saving is local; the two network actions each require their own confirmation.
class PocketSettings extends StatefulWidget {
  const PocketSettings({super.key, required this.controller, this.voiceRouteGuard,
    this.isVoiceOwnerCurrent, this.voiceOwnerChanges});

  final PerlicaPocketController controller;
  final Widget Function(Widget child)? voiceRouteGuard;
  final bool Function()? isVoiceOwnerCurrent;
  final Listenable? voiceOwnerChanges;

  static const Key screenKey = Key('perlica_pocket_settings');
  static const Key providerKey = Key('perlica_pocket_provider');
  static const Key endpointKey = Key('perlica_pocket_endpoint');
  static const Key modelKey = Key('perlica_pocket_model');
  static const Key apiKey = Key('perlica_pocket_api_key');
  static const Key saveKey = Key('perlica_pocket_save');
  static const Key consentKey = Key('perlica_pocket_consent');
  static const Key disconnectKey = Key('perlica_pocket_disconnect');
  static const Key historyKey = Key('perlica_pocket_history');
  static const Key recallKey = Key('perlica_pocket_recall');
  static const Key initiativeKey = Key('perlica_pocket_initiative');
  static const Key localReminderKey = Key('perlica_pocket_local_reminder');
  static const Key localReminderStatusKey = Key('perlica_pocket_local_reminder_status');
  static const Key clearHistoryKey = Key('perlica_pocket_clear_history');
  static const Key backKey = Key('perlica_pocket_settings_back');
  static const Key finalEndpointKey = Key('perlica_pocket_final_endpoint');
  static const Key fetchModelsKey = Key('perlica_pocket_fetch_models');
  static const Key testConnectionKey = Key('perlica_pocket_test_connection');
  static const Key modelPickerKey = Key('perlica_pocket_model_picker');
  static const Key confirmProbeKey = Key('perlica_pocket_confirm_probe');
  static const Key probeStatusKey = Key('perlica_pocket_probe_status');
  static const Key pasteKey = Key('perlica_pocket_paste_key');
  static const Key exportArchiveKey = Key('perlica_pocket_archive_export');
  static const Key previewArchiveKey = Key('perlica_pocket_archive_preview');
  static const Key restoreArchiveKey = Key('perlica_pocket_archive_restore');
  static const Key chooseArchiveKey = Key('perlica_pocket_archive_choose');
  static const Key archivePasswordKey = Key('perlica_pocket_archive_password');
  static const Key confirmArchiveKey = Key('perlica_pocket_archive_confirm');
  static const Key restorePasswordKey = Key('perlica_pocket_restore_password');
  static const Key confirmRestoreKey = Key('perlica_pocket_restore_confirm');
  static const Key archiveStatusKey = Key('perlica_pocket_archive_status');

  @override
  State<PocketSettings> createState() => _PocketSettingsState();
}

enum _Probe { models, test }

enum _ArchiveStage {
  disclosure,
  picking,
  confirming,
  executing,
  preparingRestore,
  confirmingRestore,
}

class _ArchiveOperation {
  _ArchiveOperation(this.action, this.controller, this.version, this.pageRoute);

  final PocketBackupAction action;
  final PerlicaPocketController controller;
  final PocketBackupVersion? version;
  final ModalRoute<dynamic>? pageRoute;
  _ArchiveStage stage = _ArchiveStage.disclosure;
  DialogRoute<bool>? dialog;
  bool dialogClosing = false;
  bool pickerLeft = false;
  bool pickerReturned = false;
  bool invalidated = false;
  TextEditingController? password;
  Completer<void>? changed;
  Future<void>? discard;
  Timer? restoreExpiry;

  bool get exporting => action == PocketBackupAction.export;
  bool get restoring => action == PocketBackupAction.restore;

  void signal() {
    final waiter = changed;
    changed = null;
    waiter?.complete();
  }
}

class _PocketSettingsState extends State<PocketSettings>
    with
        WidgetsBindingObserver,
        TickerProviderStateMixin,
        ModelPickerState<PocketSettings> {
  late final TextEditingController _provider = TextEditingController(
    text: widget.controller.provider,
  );
  late final TextEditingController _endpoint = TextEditingController(
    text: widget.controller.endpoint,
  );
  late final TextEditingController _model = TextEditingController(
    text: widget.controller.model,
  );
  final _apiKey = TextEditingController();
  final _apiKeyFocus = FocusNode(debugLabel: '小佩 API key');
  final _scroll = ScrollController();

  bool _foreground = true;
  bool _consent = false;
  Object? _saveOperation;
  Object? _localConfirmation;
  Object? _probeConfirmation;
  bool _probeInFlight = false;
  _Probe? _probe;
  int _draftEpoch = 0;
  int _keyFocusEpoch = 0;
  String? _probeStatus;
  List<String> _models = const [];
  ModalRoute<dynamic>? _pageRoute;
  final _backup = const PocketBackup();
  _ArchiveOperation? _archiveOperation;
  String? _archiveStatus;
  bool _archiveStatusError = false;
  String _localReminderStatus = '正在读取本机状态…';
  bool _readingLocalReminderStatus = false;

  static const _archiveChanged = '本机档案版本或授权已变化，未导出。请核对后重新发起。';
  static const _archiveUnconfirmed = '档案写入状态未确认；请先用「只读核验」检查所选文件，不要直接重试。';
  static const _restoreChanged = '本机配置、档案状态或恢复授权已变化，本次未提交恢复。';
  static const _restoreUnconfirmed = '恢复结果待查：无法确认本机档案写入结果。请核对本机记录，不要直接重试。';

  bool get _saving => _saveOperation != null;
  bool get _confirming => _localConfirmation != null;

  bool get _canAct =>
      _foreground &&
      !_saving &&
      !_confirming &&
      _probeConfirmation == null &&
      _probe == null &&
      _archiveOperation == null &&
      !widget.controller.busy;

  bool get _isCurrentPage => _pageRoute?.isCurrent ?? true;

  bool get _canEdit =>
      _foreground &&
      _isCurrentPage &&
      !_saving &&
      !_confirming &&
      _probeConfirmation == null &&
      _archiveOperation == null &&
      (!widget.controller.busy || _probeInFlight);

  bool get _canEditKey => _canEdit && _apiKeyFocus.hasFocus;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_changed);
    _apiKeyFocus.addListener(_keyFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _readLocalReminderStatus());
  }

  Future<void> _readLocalReminderStatus() async {
    if (!mounted || !_foreground || !_isCurrentPage || _readingLocalReminderStatus) return;
    _readingLocalReminderStatus = true;
    try {
      final status = await const PocketLocalReminder().status();
      if (!mounted || !_foreground || !_isCurrentPage) return;
      final text = switch (status.state) {
        PocketLocalReminderState.disabled => '当前：无已安排提醒',
        PocketLocalReminderState.armed => '当前：已安排一次本机提醒',
        PocketLocalReminderState.delivered => '当前：提醒已在本机触发',
        PocketLocalReminderState.missed => '当前：上次提醒未触发，不会补发',
        PocketLocalReminderState.dismissed => '当前：上次提醒已移除',
      };
      setState(() => _localReminderStatus = text);
    } on PocketLocalReminderException catch (error) {
      if (!mounted || !_foreground || !_isCurrentPage) return;
      final text = error.failure == PocketLocalReminderFailure.unsupported
          ? '当前：此设备不支持本机提醒'
          : '当前：本机状态暂不可确认，请打开提醒页刷新';
      setState(() => _localReminderStatus = text);
    } finally {
      _readingLocalReminderStatus = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pageRoute = ModalRoute.of(context);
    if (_isCurrentPage) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _readLocalReminderStatus());
    }
    final operation = _archiveOperation;
    if (operation != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_ownsArchive(operation) && !_archiveRouteCurrent(operation)) {
          _invalidateArchive(operation);
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_archiveOperation case final operation? when !operation.invalidated) {
      if (_foreground) {
        if (operation.stage == _ArchiveStage.picking && operation.pickerLeft) {
          operation.pickerReturned = true;
        }
      } else if (operation.stage == _ArchiveStage.picking &&
          !operation.pickerReturned &&
          state != AppLifecycleState.detached) {
        // Only the first trip into the system file picker may leave foreground.
        operation.pickerLeft = true;
      } else {
        _invalidateArchive(operation);
      }
      operation.signal();
    }
    if (!_foreground) {
      _clearApiKey();
      _draftChanged(clearModels: true);
    } else {
      _changed();
      WidgetsBinding.instance.addPostFrameCallback((_) => _readLocalReminderStatus());
    }
  }

  void _changed() {
    if (!mounted) return;
    final operation = _archiveOperation;
    operation?.signal();
    if (operation != null &&
        operation.exporting &&
        operation.stage == _ArchiveStage.confirming &&
        operation.controller.backupArchiveVersion != operation.version) {
      _invalidateArchive(operation, message: _archiveChanged);
    }
    if (operation != null &&
        operation.restoring &&
        operation.stage != _ArchiveStage.executing &&
        !_restoreSnapshotMatches(operation)) {
      final picking = operation.stage == _ArchiveStage.picking;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      // The root controller itself suspends and rereads during a picker trip.
      // A missing snapshot may recover on resume; a different one never may.
      final rereading = picking && _restoreVersion == null &&
          (operation.pickerLeft ||
              (lifecycle != null && lifecycle != AppLifecycleState.resumed));
      if (!rereading) _invalidateArchive(operation, message: _restoreChanged);
    }
    setState(() {});
  }

  void _keyFocusChanged() => _keyFocusEpoch++;

  void _invalidateProbe(
    PerlicaPocketController controller, {
    bool deferNativeCancel = false,
  }) {
    _draftEpoch++;
    final bool cancel = _probeInFlight;
    _probeInFlight = false;
    _probe = null;
    _probeStatus = null;
    if (!cancel) return;
    if (deferNativeCancel) {
      // Disposal or replacement can occur during the build phase. Do not
      // synchronously notify unrelated listeners from inside that phase.
      unawaited(Future<void>.microtask(controller.cancelModelProbe));
    } else {
      controller.cancelModelProbe();
    }
  }

  void _draftChanged({bool clearModels = false}) {
    _invalidateProbe(widget.controller);
    if (clearModels) {
      _models = const [];
      if (isModelPickerOpen) setModelPickerOpen(false);
    }
    setState(() => _consent = false);
  }

  @override
  void didUpdateWidget(covariant PocketSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    final operation = _archiveOperation;
    if (operation != null) {
      _invalidateArchive(operation, repaint: false);
    }
    final interruptedRestore = operation != null && operation.restoring &&
        operation.stage == _ArchiveStage.executing;
    _archiveStatus = interruptedRestore ? _restoreUnconfirmed : null;
    _archiveStatusError = interruptedRestore;
    oldWidget.controller.removeListener(_changed);
    _invalidateProbe(oldWidget.controller, deferNativeCancel: true);
    widget.controller.addListener(_changed);
    _clearApiKey();
    _provider.text = widget.controller.provider;
    _endpoint.text = widget.controller.endpoint;
    _model.text = widget.controller.model;
    _models = const [];
    _consent = false;
    _saveOperation = null;
    _localConfirmation = null;
    _probeConfirmation = null;
    if (isModelPickerOpen) setModelPickerOpen(false);
  }

  @override
  void dispose() {
    if (_archiveOperation case final operation?) {
      _invalidateArchive(operation, repaint: false);
    }
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_changed);
    _invalidateProbe(widget.controller, deferNativeCancel: true);
    _apiKeyFocus.removeListener(_keyFocusChanged);
    _clearApiKey();
    _apiKey.dispose();
    _apiKeyFocus.dispose();
    _provider.dispose();
    _endpoint.dispose();
    _model.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _clearApiKey() {
    _apiKeyFocus.unfocus();
    _apiKey.clear();
  }

  Future<void> _pasteApiKey() async {
    if (!_canEditKey) return;
    final int epoch = _draftEpoch;
    final int focusEpoch = _keyFocusEpoch;
    final TextEditingValue before = _apiKey.value;
    final String? text;
    try {
      text = (await services.Clipboard.getData(services.Clipboard.kTextPlain))?.text;
    } catch (_) {
      return;
    }
    if (!mounted ||
        !_canEditKey ||
        epoch != _draftEpoch ||
        focusEpoch != _keyFocusEpoch ||
        _apiKey.value != before ||
        text == null ||
        text.isEmpty) {
      return;
    }
    final selection = before.selection;
    final start = selection.isValid ? selection.start : before.text.length;
    final end = selection.isValid ? selection.end : before.text.length;
    if (start > before.text.length ||
        end > before.text.length ||
        before.text.length - (end - start) + text.length > 8192) {
      return;
    }
    final next = before.text.replaceRange(start, end, text);
    if (hasPocketUnsafeCharacters(next)) return;
    _apiKey.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    _draftChanged(clearModels: true);
  }

  Widget _keyMenu(BuildContext context, EditableTextState editable) =>
      TextFieldTapRegion(
        child: SizedBox.expand(
          child: Stack(
            children: [
              LunaActionCapsule(
                anchor: editable.contextMenuAnchors.primaryAnchor,
                actions: [
                  (
                    label: '粘贴',
                    key: PocketSettings.pasteKey,
                    onTap: () {
                      editable.hideToolbar();
                      unawaited(_pasteApiKey());
                    },
                  ),
                  if (_apiKey.text.isNotEmpty)
                    (
                      label: '全选',
                      key: null,
                      onTap: () =>
                          editable.selectAll(SelectionChangedCause.toolbar),
                    ),
                ],
              ),
            ],
          ),
        ),
      );

  String _providerName(PocketEndpoint endpoint) => _provider.text.trim().isEmpty
      ? (endpoint.providerFallback.length <= 128
            ? endpoint.providerFallback
            : '小佩 API')
      : _provider.text.trim();

  bool _validModel(String model) =>
      model.isNotEmpty &&
      model.length <= 2048 &&
      !hasPocketUnsafeCharacters(model);

  bool get _validInputKey =>
      _apiKey.text.trim().isNotEmpty &&
      _apiKey.text.length <= 8192 &&
      !hasPocketUnsafeCharacters(_apiKey.text);

  Future<void> _save() async {
    if (!_canAct) return;
    final PocketEndpoint? endpoint = normalizePocketEndpoint(_endpoint.text);
    if (endpoint == null) {
      _toast('请填写有效的 HTTPS API 地址', error: true);
      return;
    }
    final String provider = _providerName(endpoint);
    final String model = _model.text.trim();
    if (provider.length > 128 || hasPocketUnsafeCharacters(_provider.text)) {
      _toast('供应商名称须不超过 128 字符且不含控制字符', error: true);
      return;
    }
    if (!_validModel(model) ||
        hasPocketUnsafeCharacters(_model.text) ||
        !_validInputKey) {
      _toast('请填写有效的模型 ID 和小佩专用 API 密钥', error: true);
      return;
    }
    if (!_consent) {
      _toast('请先阅读并确认数据发送范围', error: true);
      return;
    }
    final controller = widget.controller;
    final int epoch = _draftEpoch;
    final operation = Object();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _saveOperation = operation);
    try {
      await controller.configure(
        provider: provider,
        endpoint: endpoint.chat.toString(),
        model: model,
        apiKey: _apiKey.text,
        consent: true,
      );
      if (!mounted ||
          widget.controller != controller ||
          epoch != _draftEpoch ||
          !_isCurrentPage) {
        return;
      }
      if (controller.configured &&
          controller.provider == provider &&
          controller.endpoint == endpoint.chat.toString() &&
          controller.model == model) {
        _toast('配置已保存；尚未发送任何对话');
      } else {
        _toast('配置未能保存，请检查当前状态', error: true);
      }
    } catch (_) {
      if (mounted &&
          identical(_saveOperation, operation) &&
          epoch == _draftEpoch &&
          _isCurrentPage) {
        _toast('配置未能保存，请检查安全存储状态', error: true);
      }
    } finally {
      if (mounted && identical(_saveOperation, operation)) {
        _clearApiKey();
        _draftChanged(clearModels: true);
        setState(() => _saveOperation = null);
      }
    }
  }

  bool _canReuseKey(PerlicaPocketController controller, String endpoint) =>
      controller.configured && controller.endpoint == endpoint;

  bool _currentProbe(PerlicaPocketController controller, int epoch) =>
      mounted &&
      _foreground &&
      widget.controller == controller &&
      epoch == _draftEpoch &&
      _isCurrentPage;

  Future<void> _runProbe(BuildContext sheetContext, _Probe action) async {
    if (!_canAct || !_isCurrentPage) return;
    final PocketEndpoint? endpoint = normalizePocketEndpoint(_endpoint.text);
    if (endpoint == null) {
      _toast('请填写有效的 HTTPS API 地址', error: true);
      return;
    }
    final String chatUrl = endpoint.chat.toString();
    final String model = _model.text.trim();
    final bool fetch = action == _Probe.models;
    if (!fetch &&
        (hasPocketUnsafeCharacters(_model.text) ||
            !PerlicaPocketBridge.validProbeModel(model, apiKey: _apiKey.text))) {
      _toast('请先填写或选择有效的模型 ID', error: true);
      return;
    }
    final controller = widget.controller;
    final bool reuse = _apiKey.text.isEmpty && _canReuseKey(controller, chatUrl);
    if (!reuse && !_validInputKey) {
      _toast('请输入该地址的小佩专用 API 密钥', error: true);
      return;
    }
    final String? savedKeyEpoch = reuse ? controller.confirmationEpoch : null;
    final int epoch = ++_draftEpoch;
    final confirmation = Object();
    final Uri target = fetch ? endpoint.models : endpoint.chat;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _probe = action;
      _probeConfirmation = confirmation;
    });
    try {
      final bool confirmed = await showLunaGlassPopup<bool>(
        sheetContext,
        builder: (dialogContext) => LunaGlassDialog(
          title: fetch ? '获取模型列表？' : '测试模型连接？',
          confirmLabel: fetch ? '确认获取' : '确认测试',
          confirmKey: PocketSettings.confirmProbeKey,
          onConfirm: () => Navigator.of(dialogContext).pop(true),
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              Text('${fetch ? 'GET' : 'POST'} $target', softWrap: true),
              if (!fetch) Text('模型：$model', softWrap: true),
              Text(
                reuse ? '使用此前保存的小佩专用密钥。' : '使用当前输入的小佩专用密钥。',
              ),
              Text(
                fetch
                    ? '只向这个地址查询模型列表，不发送聊天、人设或历史。'
                    : '只发送一条固定的合成问候，不发送聊天、人设或历史。',
              ),
              const Text('供应商可能记录或收费，具体费用由供应商决定。仅授权这一次，不保存配置。'),
            ],
          ),
        ),
      ) == true;
      if (!confirmed) return;
      if (!_currentProbe(controller, epoch) ||
          controller.busy ||
          normalizePocketEndpoint(_endpoint.text)?.chat.toString() != chatUrl ||
          (!fetch && _model.text.trim() != model) ||
          (reuse
              ? (_apiKey.text.isNotEmpty ||
                    !_canReuseKey(controller, chatUrl) ||
                    controller.confirmationEpoch != savedKeyEpoch)
              : !_validInputKey)) {
        if (mounted &&
            _foreground &&
            _isCurrentPage &&
            widget.controller == controller) {
          _toast('确认已失效，请核对后重新发起', error: true);
        }
        return;
      }
      setState(() {
        _probeConfirmation = null;
        _probeInFlight = true;
        _probeStatus = null;
      });
      if (fetch) {
        final List<String> ids = await controller.discoverModels(
          endpoint: chatUrl,
          apiKey: _apiKey.text,
        );
        if (!_currentProbe(controller, epoch)) return;
        final String draftKey = _apiKey.text;
        final models = <String>{
          for (final id in ids.take(PerlicaPocketBridge.maxProbeModels))
            if (PerlicaPocketBridge.validProbeModel(id, apiKey: draftKey))
              id,
        }.toList(growable: false);
        if (models.isNotEmpty) {
          _models = models;
          setModelPickerOpen(true);
        }
        _probeStatus = models.isEmpty
            ? '未获取到模型。可检查地址和密钥，或手动输入模型 ID。'
            : '已获取 ${models.length} 个模型；点选后仍需手动保存。';
      } else {
        final bool reachable = await controller.testModel(
          endpoint: chatUrl,
          apiKey: _apiKey.text,
          model: model,
        );
        if (!_currentProbe(controller, epoch)) return;
        _probeStatus = reachable
            ? '连接测试通过。未保存配置。'
            : '连接测试未通过。请检查地址、模型和密钥；配置未改动。';
      }
    } catch (_) {
      if (_currentProbe(controller, epoch)) {
        _probeStatus = '探测未成功；配置未改动。';
      }
    } finally {
      if (mounted &&
          (identical(_probeConfirmation, confirmation) ||
              (widget.controller == controller && epoch == _draftEpoch))) {
        setState(() {
          _probeConfirmation = null;
          _probeInFlight = false;
          _probe = null;
        });
      }
    }
  }

  void _selectModel(String value) {
    if (!_canAct) return;
    setModelPickerOpen(false);
    if (value == _model.text) return;
    _model.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    _draftChanged();
  }

  Future<void> _disconnect(BuildContext sheetContext) async {
    if (!widget.controller.configured || !_canAct) return;
    await _confirmLocalChange(
      sheetContext,
      title: '撤销小佩 API 授权？',
      message: '将删除本机已保存的小佩密钥并断开连接。要让供应商侧的旧密钥失效，还需到供应商控制台撤销；本地历史按小佩的撤权规则处理。',
      confirmLabel: '删除密钥并断开',
      failure: '撤销未完成，请检查状态',
      action: (controller) async {
        if (controller.configured) await controller.disconnect();
      },
    );
  }

  Future<void> _clearHistory(BuildContext sheetContext) async {
    if (!_canAct) return;
    await _confirmLocalChange(
      sheetContext,
      title: '永久清除小佩本机历史？',
      message: '这会删除小佩的本机对话历史，无法撤销。不会删除已导出的档案文件、供应商已收到的数据或其他 Luna 角色的记录。',
      confirmLabel: '永久清除',
      failure: '历史未能清除，请检查状态',
      action: (controller) async {
        await controller.clearHistory();
        if (mounted && _isCurrentPage && widget.controller == controller) {
          final bool cleared = controller.status == '本机历史已清除';
          _toast(
            cleared ? '小佩本机历史已清除' : controller.status,
            error: !cleared,
          );
        }
      },
    );
  }

  bool _ownsArchive(_ArchiveOperation operation) =>
      mounted && identical(_archiveOperation, operation);

  bool _archiveRouteCurrent(_ArchiveOperation operation) =>
      (!operation.restoring || identical(operation.pageRoute, _pageRoute)) &&
      (_pageRoute?.isActive ?? true) &&
      (_isCurrentPage || (operation.dialog?.isCurrent ?? false));

  bool _currentArchive(_ArchiveOperation operation) =>
      _ownsArchive(operation) &&
      !operation.invalidated &&
      identical(widget.controller, operation.controller) &&
      _archiveRouteCurrent(operation);

  PocketBackupVersion? get _restoreVersion {
    final controller = widget.controller;
    return controller.configured && controller.historyEnabled && controller.savedTurnCount == 0 && !controller.busy
        ? controller.restoreArchiveVersion
        : null;
  }

  bool _restoreSnapshotMatches(_ArchiveOperation operation) =>
      identical(widget.controller, operation.controller) &&
      operation.version != null && _restoreVersion == operation.version;

  bool _restoreCanProceed(_ArchiveOperation operation) =>
      _foreground && _currentArchive(operation) && _restoreSnapshotMatches(operation);

  void _setArchiveStatus(String? message, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _archiveStatus = message;
      _archiveStatusError = error;
    });
  }

  Future<void> _discardArchive(_ArchiveOperation operation) =>
      operation.discard ??= (operation.restoring
          ? _backup.discard().timeout(const Duration(seconds: 5))
          : _backup.discard()).catchError((Object _) {});

  void _invalidateArchive(
    _ArchiveOperation operation, {
    String? message,
    bool repaint = true,
  }) {
    if (operation.invalidated) return;
    operation.invalidated = true;
    operation.restoreExpiry?.cancel();
    if (repaint) {
      operation.password?.clear();
    } else {
      // Replacement/disposal can run during build; the editor is in an overlay.
      scheduleMicrotask(() => operation.password?.clear());
    }
    operation.signal();
    if (operation.stage != _ArchiveStage.disclosure) {
      unawaited(_discardArchive(operation));
    }
    if (repaint) {
      final executing = operation.stage == _ArchiveStage.executing;
      _setArchiveStatus(
        operation.restoring
            ? (executing ? _restoreUnconfirmed : message ?? _restoreChanged)
            : (operation.exporting && executing ? _archiveUnconfirmed : message),
        error: true,
      );
    }
    final dialog = operation.dialog;
    if (dialog != null && !operation.dialogClosing) {
      // Invalidation can be called as routes are being rebuilt or removed.
      scheduleMicrotask(() {
        if (dialog.isActive && !operation.dialogClosing) {
          dialog.navigator?.removeRoute(dialog);
        }
      });
    }
  }

  Future<bool> _waitForArchiveReturn(_ArchiveOperation operation) async {
    // A native picker result and Flutter's resumed/initialized callbacks are
    // independent. Wait briefly for a matching loaded snapshot, never a new one.
    var expired = false;
    final timer = Timer(const Duration(seconds: 5), () {
      expired = true;
      operation.signal();
    });
    try {
      while (_currentArchive(operation) && !expired) {
        if (_foreground) {
          if (!operation.exporting && !operation.restoring) return true;
          final current = operation.restoring
              ? _restoreVersion : operation.controller.backupArchiveVersion;
          if (current != null) return current == operation.version;
          if (!operation.pickerLeft) return false;
        }
        final changed = operation.changed = Completer<void>();
        await changed.future;
      }
      return false;
    } finally {
      timer.cancel();
    }
  }

  Future<bool> _archiveDialog(
    _ArchiveOperation operation,
    WidgetBuilder builder,
  ) async {
    final navigator = Navigator.of(context);
    final theme = LunaThemeScope.of(context);
    final backdrop = LunaBackdropStyle.solidColorOf(context);
    final adaptive =
        LunaBackdropStyle.glassToneOf(context) != LunaGlassTone.darkOverLight;
    final dialog = DialogRoute<bool>(
      context: context,
      builder: (dialogContext) {
        if (ModalRoute.isCurrentOf(dialogContext) == false) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_ownsArchive(operation) && !_archiveRouteCurrent(operation)) {
              _invalidateArchive(operation);
            }
          });
        }
        return LunaThemeScope(
          resolved: theme,
          child: prism.Theme(
            data: theme.prismTheme,
            child: LunaBackdropStyle(
              solidColor: backdrop,
              adaptiveGlass: adaptive,
              child: Builder(builder: builder),
            ),
          ),
        );
      },
    );
    operation.dialog = dialog;
    operation.dialogClosing = false;
    try {
      final result = await navigator.push(dialog);
      operation.dialogClosing = true;
      operation.password?.clear();
      await dialog.completed;
      return result == true;
    } finally {
      operation.dialog = null;
    }
  }

  Future<void> _runArchive(PocketBackupAction action) async {
    if (!_canAct || !_isCurrentPage) return;
    final controller = widget.controller;
    final exporting = action == PocketBackupAction.export;
    final restoring = action == PocketBackupAction.restore;
    final version = restoring ? _restoreVersion : controller.backupArchiveVersion;
    if ((exporting || restoring) && version == null) return;
    final operation = _ArchiveOperation(action, controller, version, _pageRoute);
    _clearApiKey();
    _draftChanged(clearModels: true);
    setState(() {
      _archiveOperation = operation;
      _archiveStatus = null;
    });
    try {
      final proceed = await _archiveDialog(
        operation,
        (dialogContext) => LunaGlassDialog(
          title: switch (action) {
            PocketBackupAction.export => '加密导出小佩档案？',
            PocketBackupAction.preview => '只读核验已导出的档案？',
            PocketBackupAction.restore => '恢复至本机空档案？',
          },
          confirmLabel: exporting ? '选择保存位置' : '选择档案文件',
          confirmKey: PocketSettings.chooseArchiveKey,
          onConfirm: () => Navigator.of(dialogContext).pop(true),
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              if (exporting) ...[
                const Text('文件含已存文字、音频和表情，不含 API 配置、密钥槽或临时轮次。若你曾在聊天正文写过密钥或隐私，原文仍会随档案导出。'),
                const Text('口令遗忘无法找回。仅支持系统内部存储，不使用云端、外置存储或分享。'),
                const Text('选择保存位置时，系统会创建空占位文件；取消或发生异常都不会自动删除该文件。'),
              ] else if (restoring) ...[
                const Text('仅在已保存有效配置、开启本机历史且原生确认档案为空时可用。不会合并或覆盖已有记录。'),
                const Text('仅使用系统内部存储，不联网。第一次口令只验证档案；看到摘要后需重新输入口令并明确确认，才会写入本机历史。'),
              ] else ...[
                const Text('仅核验文件完整性并显示档案版本和数量，不显示正文、不会恢复，也不会修改原记录或所选文件。'),
                const Text('仅支持系统内部存储。请使用当时导出时设定的口令；口令遗忘无法找回。'),
              ],
              const Text('请先选择文件，回到此页后再输入本次口令。'),
            ],
          ),
        ),
      );
      if (!proceed || !_currentArchive(operation) || !_foreground) return;
      if (exporting && controller.backupArchiveVersion != version) {
        _setArchiveStatus(_archiveChanged, error: true);
        return;
      }
      if (restoring && !_restoreCanProceed(operation)) {
        _invalidateArchive(operation, message: _restoreChanged);
        return;
      }
      operation.stage = _ArchiveStage.picking;
      final selected = await _backup.choose(action);
      if (!selected || !_currentArchive(operation)) return;
      if (!await _waitForArchiveReturn(operation)) {
        if (_currentArchive(operation)) {
          _setArchiveStatus(
            exporting ? _archiveChanged : (restoring
                ? _restoreChanged : '未在前台完成核验，未改动记录。'),
            error: true,
          );
        }
        return;
      }
      if (!_foreground || !_currentArchive(operation)) return;
      if (restoring) {
        await _runSelectedRestore(operation);
        return;
      }

      operation.stage = _ArchiveStage.confirming;
      final password = operation.password = TextEditingController();
      Future<({String message, bool error})>? execution;
      try {
        await _archiveDialog(
          operation,
          (dialogContext) => ValueListenableBuilder<TextEditingValue>(
            valueListenable: password,
            builder: (context, value, _) {
              final valid = validPocketBackupPassword(value.text);
              return LunaGlassDialog(
                title: exporting ? '确认本次加密导出' : '确认本次只读核验',
                confirmLabel: exporting ? '确认导出' : '确认核验',
                confirmKey: PocketSettings.confirmArchiveKey,
                onConfirm: !valid ? null : () {
                  if (!_foreground || !_currentArchive(operation) ||
                      operation.stage != _ArchiveStage.confirming) {
                    return;
                  }
                  if (exporting && controller.backupArchiveVersion != version) {
                    _invalidateArchive(operation, message: _archiveChanged);
                    return;
                  }
                  if (!validPocketBackupPassword(password.text)) return;
                  final bytes = PocketBackup.encodePassword(password.text);
                  operation.stage = _ArchiveStage.executing;
                  password.clear();
                  execution = _executeArchive(operation, bytes);
                  Navigator.of(dialogContext).pop(true);
                },
                body: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8,
                  children: [
                    Text(exporting
                        ? '本次只导出刚才选择保存位置时的档案版本。口令在本次使用后清空。'
                        : '本次只核验刚才选定的档案。口令在本次使用后清空。'),
                    TextField(
                      key: PocketSettings.archivePasswordKey,
                      controller: password,
                      decoration: const InputDecoration(labelText: '档案口令'),
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      enableInteractiveSelection: false,
                      smartDashesType: services.SmartDashesType.disabled,
                      smartQuotesType: services.SmartQuotesType.disabled,
                      autofillHints: const <String>[],
                      keyboardType: TextInputType.visiblePassword,
                      inputFormatters: [
                        services.TextInputFormatter.withFunction((old, next) =>
                            _foreground && _currentArchive(operation) &&
                                operation.stage == _ArchiveStage.confirming &&
                                !operation.dialogClosing && next.text.length <= 1024
                            ? next : old),
                      ],
                    ),
                    const Text('至少 8 个 Unicode 标量值，UTF-8 最多 1024 字节。'),
                  ],
                ),
              );
            },
          ),
        );
      } finally {
        password.clear();
        operation.password = null;
        password.dispose();
      }
      final pending = execution;
      if (pending == null) return;
      final result = await pending;
      if (_foreground && _currentArchive(operation)) {
        _setArchiveStatus(result.message, error: result.error);
      }
    } catch (_) {
      if (_foreground && _currentArchive(operation)) {
        _setArchiveStatus(
          restoring && operation.stage == _ArchiveStage.executing
              ? _restoreUnconfirmed
              : '无法选择文件；请检查所选位置是否在系统内部存储。',
          error: true,
        );
      }
    } finally {
      operation.restoreExpiry?.cancel();
      if (operation.stage != _ArchiveStage.disclosure) {
        await _discardArchive(operation);
      }
      if (_ownsArchive(operation)) setState(() => _archiveOperation = null);
    }
  }

  Future<void> _runSelectedRestore(_ArchiveOperation operation) async {
    if (!_restoreCanProceed(operation)) return;
    final draft = await _withRestorePassword<PocketBackupRestoreDraft>(
      operation,
      execute: (bytes) async {
        try {
          return await _backup.prepareRestore(operation.version!, bytes);
        } catch (_) {
          if (_restoreCanProceed(operation)) {
            _setArchiveStatus(
              '未通过恢复核验；请检查口令或档案文件，以及本机是否符合恢复条件。未提交恢复。',
              error: true,
            );
          }
          return null;
        }
      },
    );
    if (draft == null || !_restoreCanProceed(operation)) return;
    await _withRestorePassword<bool>(
      operation,
      summary: draft.preview,
      execute: (bytes) => _commitSelectedRestore(operation, draft.token, bytes),
    );
  }

  Future<T?> _withRestorePassword<T>(
    _ArchiveOperation operation, {
    PocketBackupPreview? summary,
    required Future<T?> Function(Uint8List) execute,
  }) async {
    final finalConfirmation = summary != null;
    final stage = finalConfirmation
        ? _ArchiveStage.confirmingRestore : _ArchiveStage.confirming;
    operation.stage = stage;
    final password = operation.password = TextEditingController();
    Future<T?>? pending;
    try {
      await _archiveDialog(
        operation,
        (dialogContext) => ValueListenableBuilder<TextEditingValue>(
          valueListenable: password,
          builder: (_, value, _) => LunaGlassDialog(
            title: finalConfirmation ? '再次确认恢复到本机' : '第一次输入：核验恢复档案',
            confirmLabel: finalConfirmation ? '确认写入本机档案' : '核验档案（不写入）',
            confirmKey: finalConfirmation
                ? PocketSettings.confirmRestoreKey : PocketSettings.confirmArchiveKey,
            onConfirm: !validPocketBackupPassword(value.text) ? null : () {
              if (operation.stage != stage ||
                  operation.dialog?.isCurrent != true || operation.dialogClosing) {
                return;
              }
              if (!_restoreCanProceed(operation)) {
                _invalidateArchive(operation, message: _restoreChanged);
                return;
              }
              if (!validPocketBackupPassword(password.text)) return;
              final bytes = PocketBackup.encodePassword(password.text);
              password.clear();
              if (finalConfirmation) {
                operation.restoreExpiry?.cancel();
                operation.stage = _ArchiveStage.executing;
              } else {
                operation.stage = _ArchiveStage.preparingRestore;
                // Start before native issues the token so the UI window is no
                // longer than native's. Native expiry remains authoritative.
                operation.restoreExpiry = Timer(PocketBackup.restoreTokenLifetime, () {
                  if (_ownsArchive(operation)) {
                    _invalidateArchive(operation, message: '本次恢复确认已过期，未提交恢复。');
                  }
                });
              }
              pending = execute(bytes);
              if (operation.dialog?.isCurrent == true && !operation.dialogClosing) {
                Navigator.of(dialogContext).pop(true);
              }
            },
            body: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                if (summary case final info?) ...[
                  Text('档案版本 ${info.schema} · 对话 ${info.turns} 条 · '
                      '表情 ${info.stickers} 个 · 音频 ${info.voices} 条。'),
                  const Text('只写入本机空档案，不改动所选文件。请重新输入档案口令；确认仅在短时间内有效。'),
                ] else
                  const Text('此次只核验所选档案，不写入任何记录。核验口令不会保留到下一步。'),
                TextField(
                  key: finalConfirmation
                      ? PocketSettings.restorePasswordKey : PocketSettings.archivePasswordKey,
                  controller: password,
                  decoration: InputDecoration(labelText: finalConfirmation ? '重新输入档案口令' : '档案口令'),
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  enableInteractiveSelection: false,
                  smartDashesType: services.SmartDashesType.disabled,
                  smartQuotesType: services.SmartQuotesType.disabled,
                  autofillHints: const <String>[],
                  keyboardType: TextInputType.visiblePassword,
                  inputFormatters: [
                    services.TextInputFormatter.withFunction((old, next) =>
                        _restoreCanProceed(operation) &&
                            operation.stage == stage &&
                            operation.dialog?.isCurrent == true &&
                            !operation.dialogClosing && next.text.length <= 1024
                        ? next : old),
                  ],
                ),
                const Text('至少 8 个 Unicode 标量值，UTF-8 最多 1024 字节。'),
              ],
            ),
          ),
        ),
      );
    } finally {
      password.clear();
      operation.password = null;
      password.dispose();
    }
    final response = pending;
    return response == null ? null : await response;
  }

  Future<bool> _commitSelectedRestore(
    _ArchiveOperation operation,
    String token,
    Uint8List bytes,
  ) async {
    final PocketBackupVersion receipt;
    try {
      receipt = await _backup.commitRestore(operation.version!, token, bytes);
    } on PocketBackupException catch (error) {
      if (error.unconfirmed) {
        await _readAfterUnconfirmedRestore(operation);
      } else if (_foreground && _currentArchive(operation)) {
        _setArchiveStatus(
          '未写入本机档案。请核对档案口令和恢复条件；未自动重试。',
          error: true,
        );
      }
      return false;
    } catch (_) {
      await _readAfterUnconfirmedRestore(operation);
      return false;
    }

    if (!_foreground || !_currentArchive(operation)) {
      await _readAfterUnconfirmedRestore(operation);
      return false;
    }
    final bool verified;
    try {
      verified = await operation.controller.reloadAfterRestore(
        revision: receipt.revision,
        version: receipt.version,
      );
    } catch (_) {
      await _readAfterUnconfirmedRestore(operation);
      return false;
    }
    if (_foreground && _currentArchive(operation)) {
      _setArchiveStatus(verified ? '已恢复到本机，档案回读已核对。' : _restoreUnconfirmed,
          error: !verified);
    }
    return verified;
  }

  Future<void> _readAfterUnconfirmedRestore(_ArchiveOperation operation) async {
    if (_foreground && _currentArchive(operation)) {
      _setArchiveStatus(_restoreUnconfirmed, error: true);
    }
    // End native selection/commit authority before rereading. A read never
    // promotes an absent or malformed acknowledgement into a success.
    await _discardArchive(operation);
    try {
      await operation.controller.refreshAfterUnconfirmedRestore();
    } catch (_) {
      // An unreadable state remains unconfirmed; never replay the write.
    }
  }

  Future<({String message, bool error})> _executeArchive(
    _ArchiveOperation operation,
    Uint8List bytes,
  ) async {
    try {
      if (operation.exporting) {
        await _backup.export(operation.version!, bytes);
        return (message: '加密档案已导出；可用「只读核验」检查文件。', error: false);
      }
      final result = await _backup.preview(bytes);
      return (
        message: '只读核验通过：档案版本 ${result.schema} · 对话 ${result.turns} 条 · '
            '表情 ${result.stickers} 个 · 音频 ${result.voices} 条。未改动原记录。',
        error: false,
      );
    } on PocketBackupException catch (error) {
      if (error.unconfirmed) {
        return (message: _archiveUnconfirmed, error: true);
      }
      return (
        message: operation.exporting
            ? '档案未导出；请检查本机档案状态及保存位置。未自动重试。'
            : '未通过核验；请检查口令或档案文件。未改动原记录，未自动重试。',
        error: true,
      );
    }
  }

  Future<void> _confirmLocalChange(
    BuildContext sheetContext, {
    required String title,
    required String message,
    required String confirmLabel,
    required String failure,
    required Future<void> Function(PerlicaPocketController) action,
  }) async {
    final controller = widget.controller;
    _clearApiKey();
    _draftChanged(clearModels: true);
    final int epoch = _draftEpoch;
    final operation = Object();
    setState(() => _localConfirmation = operation);
    try {
      final bool confirmed = await showLunaDestructiveConfirmation(
        sheetContext,
        title: title,
        message: message,
        confirmLabel: confirmLabel,
      );
      if (confirmed && _currentProbe(controller, epoch) && !controller.busy) {
        await action(controller);
      }
    } catch (_) {
      if (_currentProbe(controller, epoch)) _toast(failure, error: true);
    } finally {
      if (mounted && identical(_localConfirmation, operation)) {
        setState(() => _localConfirmation = null);
      }
    }
  }

  void _toast(String message, {bool error = false}) {
    if (mounted) showLunaToast(context, message, isError: error);
  }

  Future<void> _toggle(
    bool next,
    Future<void> Function(bool) action,
    String failure,
  ) async {
    if (!_canAct) return;
    try {
      await action(next);
    } catch (_) {
      if (mounted && _isCurrentPage) _toast(failure, error: true);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<Object?>(
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) return;
      if (_archiveOperation case final operation?) {
        _invalidateArchive(operation, repaint: false);
      }
      _clearApiKey();
      _invalidateProbe(widget.controller, deferNativeCancel: true);
      _consent = false;
    },
    child: LunaSettingsPage(
      screenKey: PocketSettings.screenKey,
      controller: _scroll,
      adaptiveGlass: true,
      header: LunaGlassPageHeader(
        title: '小佩私聊模型',
        backButtonKey: PocketSettings.backKey,
        onBack: () => Navigator.of(context).maybePop(),
      ),
      onBackgroundTap: () => FocusManager.instance.primaryFocus?.unfocus(),
      buildChildren: _buildSettings,
    ),
  );

  List<Widget> _buildSettings(BuildContext context) {
    final controller = widget.controller;
    final PocketEndpoint? endpoint = normalizePocketEndpoint(_endpoint.text);
    final bool canEdit = _canEdit;
    final bool canAct = _canAct;
    final bool badAddress = endpoint == null && _endpoint.text.isNotEmpty;
    final String defaultProvider = endpoint == null
        ? '留空使用域名'
        : _providerName(endpoint);
    final ink = LunaBackdropStyle.glassForegroundOf(context);
    final accent = LunaThemeScope.of(context).accentColor;
    return [
      _section(context, title: '连接 · OpenAI 兼容', children: [
        _field(
          context,
          controller: _endpoint,
          label: 'API 地址',
          hint: 'https://…/v1/chat/completions',
          key: PocketSettings.endpointKey,
          keyboardType: TextInputType.url,
          maxLines: 2,
          enabled: canEdit,
          onChanged: (_) => _draftChanged(clearModels: true),
        ),
        if (endpoint != null) ...[
          _caption(context, '最终请求地址'),
          SelectableText(
            endpoint.chat.toString(),
            key: PocketSettings.finalEndpointKey,
            style: TextStyle(color: ink, fontSize: 13, height: 1.25),
          ),
        ] else
          _caption(
            context,
            badAddress
                ? '仅允许 HTTPS，不含账号、查询参数、片段或控制字符。'
                : '粘贴 Base URL 或完整的聊天请求地址。',
            error: badAddress,
          ),
        const LunaGlassCardDivider(),
        LayoutBuilder(
          builder: (context, constraints) {
            final providerField = _field(
              context,
              controller: _provider,
              label: '供应商名称（选填）',
              hint: defaultProvider,
              key: PocketSettings.providerKey,
              enabled: canEdit,
              onChanged: (_) => _draftChanged(),
            );
            final keyField = _field(
              context,
              controller: _apiKey,
              label: '小佩 API 密钥',
              hint: controller.configured ? '更改配置请重新粘贴' : '粘贴专用密钥',
              key: PocketSettings.apiKey,
              keyboardType: TextInputType.visiblePassword,
              focus: _apiKeyFocus,
              obscure: true,
              enabled: canEdit,
              onChanged: (_) => _draftChanged(clearModels: true),
            );
            final bool wide = constraints.maxWidth >=
                530 * MediaQuery.textScalerOf(context).scale(1);
            return wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: providerField),
                      const SizedBox(width: 16),
                      Expanded(child: keyField),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [providerField, keyField],
                  );
          },
        ),
      ]),
      const SizedBox(height: 12),
      _section(context, title: '模型', children: [
        _field(
          context,
          controller: _model,
          label: '模型 ID',
          hint: '手动输入，或从列表选择',
          key: PocketSettings.modelKey,
          enabled: canEdit,
          action: TextInputAction.done,
          onChanged: (_) => _draftChanged(),
        ),
        if (_models.isNotEmpty) ...[
          const LunaGlassCardDivider(),
          Semantics(
            expanded: isModelPickerOpen,
            child: LunaSettingsRow(
              rowKey: PocketSettings.modelPickerKey,
              icon: (color) => LunaGlyph.sparkleStar(size: 19, color: color),
              title: '选择模型',
              trailingText: _model.text.trim().isEmpty ? '未选择' : _model.text.trim(),
              wrapValue: true,
              chevronProgress: modelPickerMotion,
              onTap: canAct ? toggleModelPicker : null,
            ),
          ),
          LunaModelOptions(
            motion: modelPickerMotion,
            expanded: isModelPickerOpen,
            models: _models,
            primaryModel: _model.text.trim(),
            accent: accent,
            onSelect: canAct ? _selectModel : null,
          ),
        ],
        LunaModelNetworkActions(
          fetchKey: PocketSettings.fetchModelsKey,
          testKey: PocketSettings.testConnectionKey,
          fetching: _probe == _Probe.models && _probeInFlight,
          testing: _probe == _Probe.test && _probeInFlight,
          onFetch: canAct ? () => _runProbe(context, _Probe.models) : null,
          onTest: canAct ? () => _runProbe(context, _Probe.test) : null,
        ),
        if (_probeStatus case final String status)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _caption(context, status, key: PocketSettings.probeStatusKey),
            ),
          ),
        const LunaGlassCardDivider(),
         PocketReadAloudSettingsTile(routeGuard: widget.voiceRouteGuard,
           isOwnerCurrent: widget.isVoiceOwnerCurrent, ownerChanges: widget.voiceOwnerChanges),
      ]),
      const SizedBox(height: 12),
      _section(context, title: '授权与保存', children: [
        _switchRow(
          context,
          key: PocketSettings.consentKey,
          title: '允许向所填地址发送小佩对话',
          value: _consent,
          onChanged: canAct ? (value) => setState(() => _consent = value) : null,
        ),
        _caption(
          context,
          '聊天页另行确认后，才发你发送的文字及你另行允许的历史。API 使用小佩专用密钥，供应商可能留存或收费。',
        ),
        LunaSettingsRow(
          rowKey: PocketSettings.saveKey,
          icon: (color) => LunaGlyph.check(size: 18, color: color),
          title: _saving ? '保存中…' : '保存配置（不发送）',
          showChevron: false,
          verticalPadding: 12,
          onTap: canAct ? _save : null,
        ),
        if (controller.configured) ...[
          const LunaGlassCardDivider(),
          LunaSettingsRow(
            rowKey: PocketSettings.disconnectKey,
            icon: (color) => LunaGlyph.trash(size: 18, color: color),
            title: '删除本机密钥并断开 API…',
            wrapTitle: true,
            titleColor: lunaSettingsErrorColor(context),
            showChevron: false,
            onTap: canAct ? () => _disconnect(context) : null,
          ),
        ],
        _caption(context, '状态：${controller.status}'),
        if (controller.configured)
          _caption(
            context,
            '已保存：${controller.provider} · ${controller.model}\n已授权地址：${controller.endpoint}',
          ),
        if (controller.needsConfirmation)
          _caption(context, '首次外发仍需在小佩聊天页单独确认。'),
      ]),
      const SizedBox(height: 12),
      _section(context, title: '数据与行为', children: [
        _caption(
          context,
          '本机已保存对话：${controller.savedTurnCount} 条（此处不显示正文）',
          key: const Key('perlica_pocket_record_count'),
        ),
        _caption(
          context,
          !controller.historyEnabled
              ? '当前不可读取档案占用；历史未启用。'
              : controller.archiveNearLimit
              ? '当前可读取档案序列化估算约 ${(controller.archiveBytes / 1024).ceil()} KiB / ${(controller.archiveLimitBytes / 1024).floor()} KiB，接近上限；新回合可能无法保存。'
              : '当前可读取档案序列化估算约 ${(controller.archiveBytes / 1024).ceil()} KiB / ${(controller.archiveLimitBytes / 1024).floor()} KiB；不显示正文。',
          key: const Key('perlica_pocket_archive_health'),
        ),
        _switchRow(
          context,
          key: PocketSettings.historyKey,
          title: '在这部手机保存对话',
          subtitle: '保存本人发出的内容、模型回复及必要上文；关闭后不保存新对话。',
          value: controller.historyEnabled,
          onChanged: canAct && controller.configured
              ? (value) => _toggle(value, controller.setHistory, '历史设置未保存')
              : null,
        ),
        const LunaGlassCardDivider(),
        _switchRow(
          context,
          key: PocketSettings.recallKey,
          title: '允许把相关历史发给当前模型',
          subtitle: '开启只允许生成本机预览。聊天中仍须逐次查看并确认具体内容；供应商可能留存。',
          value: controller.recallEnabled,
          onChanged: canAct && controller.configured && controller.historyEnabled
              ? (value) => _toggle(value, controller.setRecall, '回忆设置未保存')
              : null,
        ),
        const LunaGlassCardDivider(),
        _switchRow(
          context,
          key: PocketSettings.initiativeKey,
          title: '小佩前台建议',
          subtitle: '默认关闭；只在私聊前台展示建议，不会联网或发后台消息。',
          value: controller.initiativeEnabled,
          onChanged: canAct
              ? (value) => _toggle(value, controller.setInitiative, '主动设置未保存')
              : null,
        ),
        const LunaGlassCardDivider(),
        LunaSettingsRow(
          rowKey: PocketSettings.localReminderKey,
          icon: (color) => LunaGlyph.sparkleStar(size: 18, color: color),
          title: '本机后台提醒…',
          subtitle: '固定文字、独立于前台建议；不调用模型、不联网。每次一条，可单独取消。',
          onTap: !canAct ? null : () async {
            await Navigator.of(context).push<void>(
              LunaGlassPageRoute<void>(builder: (_) => const PocketLocalReminderScreen()),
            );
            _readLocalReminderStatus();
          },
        ),
        _caption(context, _localReminderStatus, key: PocketSettings.localReminderStatusKey),
        const LunaGlassCardDivider(),
        LunaSettingsRow(
          rowKey: PocketSettings.clearHistoryKey,
          icon: (color) => LunaGlyph.trash(size: 18, color: color),
          title: '清除小佩本机历史…',
          subtitle: '不删除「更多」中单独保留的本机文字草稿。',
          titleColor: lunaSettingsErrorColor(context),
          showChevron: false,
          onTap: canAct ? () => _clearHistory(context) : null,
        ),
      ]),
      const SizedBox(height: 12),
      _section(context, title: '小佩档案', children: [
        _caption(context, '独立加密备份；只读核验不会恢复或改动本机记录。'),
        _caption(context, '导出和恢复仅包含聊天历史，不包括「更多」中单独加密保留的文字草稿。'),
        if (controller.backupArchiveVersion == null)
          _caption(context, '本机历史可用且空闲时才可导出；核验不需要配置 API。'),
        LunaSettingsRow(
          rowKey: PocketSettings.exportArchiveKey,
          icon: (color) => LunaGlyph.download(size: 18, color: color),
          title: '独立加密导出…',
          showChevron: false,
          onTap: canAct && controller.backupArchiveVersion != null
              ? () => _runArchive(PocketBackupAction.export)
              : null,
        ),
        const LunaGlassCardDivider(),
        LunaSettingsRow(
          rowKey: PocketSettings.previewArchiveKey,
          icon: (color) => LunaGlyph.shield(size: 18, color: color),
          title: '只读核验已导出文件…',
          showChevron: false,
          onTap: canAct ? () => _runArchive(PocketBackupAction.preview) : null,
        ),
        const LunaGlassCardDivider(),
        LunaSettingsRow(
          rowKey: PocketSettings.restoreArchiveKey,
          icon: (color) => LunaGlyph.shield(size: 18, color: color),
          title: '恢复至本机空档案…',
          subtitle: '仅限已配置、已开启本机历史且档案严格为空。不合并、不覆盖。',
          showChevron: false,
          onTap: canAct && _restoreVersion != null
              ? () => _runArchive(PocketBackupAction.restore)
              : null,
        ),
        if (_archiveStatus case final status?)
          Semantics(
            liveRegion: true,
            child: _caption(
              context,
              status,
              key: PocketSettings.archiveStatusKey,
              error: _archiveStatusError,
            ),
          ),
      ]),
      const SizedBox(height: 10),
      _caption(
        context,
        '离开页面或退到后台会清除输入的密钥。此设置只用于小佩私聊，不改变小佩社交或其他 Luna 角色的模型与密钥，也不会自动联网。',
      ),
    ];
  }

  Widget _field(
    BuildContext context, {
    required TextEditingController controller,
    required String label,
    required String hint,
    required Key key,
    required bool enabled,
    required ValueChanged<String> onChanged,
    TextInputType? keyboardType,
    FocusNode? focus,
    bool obscure = false,
    int maxLines = 1,
    TextInputAction action = TextInputAction.next,
  }) {
    final ink = LunaBackdropStyle.glassForegroundOf(context);
    final field = TextField(
      key: key,
      controller: controller,
      focusNode: focus,
      enabled: enabled,
      readOnly: !enabled,
      contextMenuBuilder: obscure ? _keyMenu : buildLunaTextMenu,
      inputFormatters: obscure
          ? [
              services.TextInputFormatter.withFunction(
                (oldValue, newValue) => _canEditKey ? newValue : oldValue,
              ),
            ]
          : null,
      obscureText: obscure,
      enableSuggestions: false,
      autocorrect: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: services.SmartDashesType.disabled,
      smartQuotesType: services.SmartQuotesType.disabled,
      autofillHints: const <String>[],
      keyboardType: keyboardType,
      textInputAction: action,
      minLines: 1,
      maxLines: maxLines,
      onChanged: (text) {
        if (obscure && !_canEditKey) return;
        onChanged(text);
      },
      onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      style: TextStyle(color: ink, fontSize: 15),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: TextStyle(color: ink.withValues(alpha: .78), fontSize: 14),
        hintText: hint,
        hintStyle: TextStyle(color: ink.withValues(alpha: .62), fontSize: 14),
        floatingLabelBehavior: FloatingLabelBehavior.always,
        isDense: true,
        border: InputBorder.none,
        contentPadding: const EdgeInsets.fromLTRB(0, 8, 0, 6),
      ),
    );
    if (!obscure) return field;
    return Actions(
      actions: {
        PasteTextIntent: CallbackAction<PasteTextIntent>(
          onInvoke: (_) {
            unawaited(_pasteApiKey());
            return null;
          },
        ),
      },
      child: field,
    );
  }

  Widget _section(
    BuildContext context, {
    required String title,
    required List<Widget> children,
  }) => LunaSurface(
    borderRadius: prism.AppCorner.xl,
    rimIntensity: .62,
    frostStrength: .39,
    padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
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
        const SizedBox(height: 4),
        ...children,
      ],
    ),
  );

  Widget _caption(
    BuildContext context,
    String text, {
    Key? key,
    bool error = false,
  }) => Text(
    text,
    key: key,
    style: TextStyle(
      color: error
          ? lunaSettingsErrorColor(context)
          : LunaBackdropStyle.glassForegroundOf(context).withValues(alpha: .78),
      height: 1.35,
      fontSize: 13,
    ),
  );

  Widget _switchRow(
    BuildContext context, {
    required Key key,
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: LunaBackdropStyle.glassForegroundOf(context),
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (subtitle != null) _caption(context, subtitle),
            ],
          ),
        ),
        const SizedBox(width: 12),
        LunaPrismSwitch(
          key: key,
          semanticLabel: title,
          value: value,
          onChanged: onChanged,
        ),
      ],
    ),
  );
}
