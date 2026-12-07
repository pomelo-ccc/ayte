import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../../icons/brand_logos.dart';
import '../../ide/ide_button.dart';
import '../../ide/ide_hover.dart';
import '../../ide/ide_menu.dart';
import '../../kernel/antigravity/antigravity_cli.dart';
import '../../kernel/claude_code/claude_cli_transport.dart';
import '../../kernel/claude_code/claude_code_transport.dart'
    show ClaudeUnavailable;
import '../../kernel/claude_code/claude_core_setting.dart';
import '../../kernel/claude_code/claude_path_setting.dart';
import '../../kernel/codebuddy/codebuddy_cli.dart';
import '../../kernel/codex/codex_process_transport.dart';
import '../../kernel/kernel_registry.dart';
import '../../kernel/kernel_settings.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../../workspace/window_controls.dart';
import '../../workspace/workspace.dart';
import '../settings_dialog.dart' show SettingsOpener, SettingsSection;
import '../user_settings.dart';
import 'data_dir_page.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// Descriptor driving each built-in kernel card in [KernelsSettingsPage].
class _KernelSpec {
  const _KernelSpec({
    required this.id,
    required this.label,
    required this.commandHint,
    required this.pathKey,
    required this.pathPlaceholder,
    required this.parsePath,
    required this.currentPath,
    required this.defaultStatus,
    required this.defaultDataDir,
    this.accountsSection,
    this.installCommand,
    this.canAutoInstall = false,
  });

  final String id;
  final String label;
  final String commandHint;
  final String pathKey;
  final String pathPlaceholder;
  final String? Function(Object? value) parsePath;
  final String? Function() currentPath;
  final Future<LocalClaudeStatus?> Function() defaultStatus;
  final Future<String?> Function() defaultDataDir;
  final SettingsSection? accountsSection;
  final String? installCommand;
  final bool canAutoInstall;
}

final List<_KernelSpec> _kernelSpecs = [
  _KernelSpec(
    id: antigravityBuiltinProviderId,
    label: 'Antigravity',
    commandHint: 'agy',
    pathKey: AntigravityPathSetting.settingKey,
    pathPlaceholder: '~/.local/bin/agy',
    parsePath: AntigravityPathSetting.parse,
    currentPath: () => AntigravityPathSetting.current(),
    defaultStatus: LocalAntigravity.status,
    defaultDataDir: LocalAntigravity.dataDirectory,
    accountsSection: SettingsSection.antigravityAccounts,
    installCommand: '~/.local/bin/agy',
  ),
  _KernelSpec(
    id: codebuddyBuiltinProviderId,
    label: 'CodeBuddy',
    commandHint: 'codebuddy / cbc',
    pathKey: CodeBuddyPathSetting.settingKey,
    pathPlaceholder: 'codebuddy',
    parsePath: CodeBuddyPathSetting.parse,
    currentPath: () => CodeBuddyPathSetting.current(),
    defaultStatus: LocalCodeBuddy.status,
    defaultDataDir: LocalCodeBuddy.dataDirectory,
    accountsSection: SettingsSection.codebuddyAccounts,
    installCommand: LocalCodeBuddy.installCommand,
    canAutoInstall: true,
  ),
  _KernelSpec(
    id: claudeCodeKernelId,
    label: 'Claude Code',
    commandHint: 'claude',
    pathKey: ClaudeCodePathSetting.settingKey,
    pathPlaceholder: '~/.local/bin/claude',
    parsePath: ClaudeCodePathSetting.parse,
    currentPath: () => ClaudeCodePathSetting.current(),
    defaultStatus: LocalClaudeCli.status,
    defaultDataDir: LocalClaudeCli.dataDirectory,
    installCommand: 'npm install -g @anthropic-ai/claude-code',
  ),
  _KernelSpec(
    id: codexKernelId,
    label: 'Codex',
    commandHint: 'codex',
    pathKey: CodexPathSetting.settingKey,
    pathPlaceholder: 'codex',
    parsePath: CodexPathSetting.parse,
    currentPath: () => CodexPathSetting.current(),
    defaultStatus: LocalCodex.status,
    defaultDataDir: LocalCodex.dataDirectory,
    installCommand: 'npm install -g @openai/codex',
  ),
];

/// Settings → Kernels: centralized management for Ayte's 4 built-in kernels
/// (default kernel, enablement, core mode, startup prewarm/keep-alive,
/// executable paths, data directories, extra launch flags, and active processes).
class KernelsSettingsPage extends StatefulWidget {
  const KernelsSettingsPage({
    super.key,
    this.settings,
    this.workspace,
    this.antigravityStatus,
    this.antigravityInstallations,
    this.updateAntigravity,
    this.statusProbe,
    this.dataDirLookup,
    this.pickExecutable,
    this.revealPath,
    this.installCodeBuddy,
  });

  final UserSettings? settings;
  final Workspace? workspace;
  final Future<LocalClaudeStatus?> Function()? antigravityStatus;
  final Future<AntigravityInstallationsReport?> Function()?
  antigravityInstallations;
  final Future<AntigravityCliUpdateResult> Function()? updateAntigravity;
  final Future<LocalClaudeStatus?> Function(String kernelId)? statusProbe;
  final Future<String?> Function(String kernelId)? dataDirLookup;
  final Future<String?> Function()? pickExecutable;
  final Future<void> Function(String path)? revealPath;
  final Future<void> Function()? installCodeBuddy;

  @override
  State<KernelsSettingsPage> createState() => _KernelsSettingsPageState();
}

class _KernelsSettingsPageState extends State<KernelsSettingsPage> {
  final Map<String, Future<LocalClaudeStatus?>> _statusFutures = {};
  final Map<String, Future<String?>> _dataDirFutures = {};
  Future<AntigravityInstallationsReport?>? _antigravityInstallationsFuture;
  final Map<String, bool> _checking = {};
  final Map<String, bool> _installing = {};
  final Map<String, bool> _updating = {};
  final Map<String, String?> _feedback = {};
  final Map<String, bool> _feedbackError = {};
  final Map<String, String?> _lastConfiguredPath = {};
  final Set<String> _collapsedKernels = {};
  String? _retriesDraft;
  String? _retriesError;
  String? _nudgeDraft;
  String? _nudgeError;
  bool _stoppingAll = false;

  void _toggleKernelCard(String kernelId) => setState(() {
    if (!_collapsedKernels.remove(kernelId)) {
      _collapsedKernels.add(kernelId);
    }
  });

  @override
  void initState() {
    super.initState();
    for (final spec in _kernelSpecs) {
      _lastConfiguredPath[spec.id] = _configuredPath(spec);
      _refreshStatus(spec, notify: false);
      _dataDirFutures[spec.id] = _probeDataDir(spec);
    }
  }

  @override
  void didUpdateWidget(KernelsSettingsPage old) {
    super.didUpdateWidget(old);
    for (final spec in _kernelSpecs) {
      final path = _configuredPath(spec);
      if (path != _lastConfiguredPath[spec.id]) {
        _lastConfiguredPath[spec.id] = path;
        _refreshStatus(spec, notify: false);
      }
    }
  }

  String? _configuredPath(_KernelSpec spec) {
    if (widget.settings case final s?) {
      return spec.parsePath(s[spec.pathKey]);
    }
    return spec.currentPath();
  }

  Set<String> get _disabledKernels {
    if (widget.settings case final s?) {
      return KernelSettings.parseDisabled(s[KernelSettings.disabledKey]);
    }
    return KernelSettings.disabled();
  }

  bool _isEnabled(String id) => !_disabledKernels.contains(id);

  String? get _defaultKernel {
    if (widget.settings case final s?) {
      return KernelSettings.parseDefaultKernel(s[KernelSettings.defaultKey]);
    }
    return KernelSettings.defaultKernel();
  }

  bool get _prewarmOnStartup {
    if (widget.settings case final s?) {
      return KernelSettings.parseBool(s[KernelSettings.prewarmKey]);
    }
    return KernelSettings.prewarmOnStartup();
  }

  bool get _keepAlive {
    if (widget.settings case final s?) {
      return KernelSettings.parseBool(s[KernelSettings.keepAliveKey]);
    }
    return KernelSettings.keepAlive();
  }

  String _extraArgs(String kernelId) {
    if (widget.settings case final s?) {
      return KernelSettings.parseExtraArgsMap(
            s[KernelSettings.extraArgsKey],
          )[kernelId] ??
          '';
    }
    return KernelSettings.rawExtraArgsFor(kernelId);
  }

  ClaudeCore get _claudeCore {
    if (widget.settings case final s?) {
      return ClaudeCore.parse(s[ClaudeCore.settingKey]);
    }
    return ClaudeCore.current();
  }

  bool get _antigravityUseAcp {
    if (widget.settings case final s?) {
      return KernelSettings.parseBool(s[KernelSettings.antigravityUseAcpKey]);
    }
    return KernelSettings.antigravityUseAcp();
  }

  int? get _antigravityMaxApiRetries {
    if (widget.settings case final s?) {
      return KernelSettings.parseOptionalInt(
        s[KernelSettings.antigravityMaxApiRetriesKey],
      );
    }
    return KernelSettings.antigravityMaxApiRetries();
  }

  int? get _antigravityBgIdleNudgeSeconds {
    if (widget.settings case final s?) {
      return KernelSettings.parseOptionalInt(
        s[KernelSettings.antigravityBgIdleNudgeSecondsKey],
      );
    }
    return KernelSettings.antigravityBgIdleNudgeSeconds();
  }

  Future<void> _writeSetting(String key, Object? value) async {
    final s = widget.settings;
    if (s == null) return;
    await s.update(key, value);
  }

  Future<void> _setKernelEnabled(_KernelSpec spec, bool enabled) async {
    final next = Set<String>.from(_disabledKernels);
    if (enabled) {
      next.remove(spec.id);
    } else {
      final remaining = _kernelSpecs.where(
        (k) => k.id != spec.id && !next.contains(k.id),
      );
      if (remaining.isEmpty) return;
      next.add(spec.id);
      if (_defaultKernel == spec.id) {
        await _setDefaultKernel(null);
      }
    }
    if (widget.settings != null) {
      await _writeSetting(
        KernelSettings.disabledKey,
        KernelSettings.toDisabledJson(next),
      );
    } else {
      await KernelSettings.saveDisabled(next);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setDefaultKernel(String? kernelId) async {
    if (widget.settings != null) {
      await _writeSetting(
        KernelSettings.defaultKey,
        KernelSettings.toDefaultJson(kernelId),
      );
    } else {
      await KernelSettings.saveDefault(kernelId);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setPrewarm(bool value) async {
    if (widget.settings != null) {
      await _writeSetting(KernelSettings.prewarmKey, value ? true : null);
    } else {
      await KernelSettings.savePrewarm(value);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setKeepAlive(bool value) async {
    if (widget.settings != null) {
      await _writeSetting(KernelSettings.keepAliveKey, value ? true : null);
    } else {
      await KernelSettings.saveKeepAlive(value);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setCore(ClaudeCore core) async {
    await _writeSetting(
      ClaudeCore.settingKey,
      core == ClaudeCore.fallback ? null : core.name,
    );
    if (mounted) setState(() {});
  }

  Future<void> _setPath(_KernelSpec spec, String raw) async {
    final trimmed = raw.trim();
    final value = trimmed.isEmpty ? null : trimmed;
    await _writeSetting(spec.pathKey, value);
    _lastConfiguredPath[spec.id] = value;
    _feedback.remove(spec.id);
    _refreshStatus(spec);
  }

  Future<void> _setExtraArgs(_KernelSpec spec, String raw) async {
    final trimmed = raw.trim();
    if (widget.settings != null) {
      final map = Map<String, String>.from(
        KernelSettings.parseExtraArgsMap(
          widget.settings![KernelSettings.extraArgsKey],
        ),
      );
      if (trimmed.isEmpty) {
        map.remove(spec.id);
      } else {
        map[spec.id] = trimmed;
      }
      await _writeSetting(
        KernelSettings.extraArgsKey,
        KernelSettings.toExtraArgsJson(map),
      );
    } else {
      await KernelSettings.saveExtraArgs(spec.id, trimmed);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setAntigravityUseAcp(bool value) async {
    if (widget.settings != null) {
      await _writeSetting(
        KernelSettings.antigravityUseAcpKey,
        value ? true : null,
      );
    } else {
      await KernelSettings.saveAntigravityUseAcp(value);
    }
    if (mounted) setState(() {});
  }

  Future<void> _setAntigravityOptionalInt({
    required String key,
    required Future<void> Function(int? value) saveFallback,
    required String raw,
    required void Function(String? draft) setDraft,
    required void Function(String? error) setError,
  }) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      if (mounted) {
        setState(() {
          setDraft(null);
          setError(null);
        });
      }
      if (widget.settings != null) {
        await _writeSetting(key, null);
      } else {
        await saveFallback(null);
      }
      if (mounted) setState(() {});
      return;
    }
    final parsed = KernelSettings.parseOptionalInt(trimmed);
    if (parsed == null) {
      if (mounted) {
        setState(() {
          setDraft(trimmed);
          setError(context.l10n.kernelsInvalidNonNegativeInt);
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        setDraft('$parsed');
        setError(null);
      });
    }
    if (widget.settings != null) {
      await _writeSetting(key, parsed);
    } else {
      await saveFallback(parsed);
    }
    if (mounted) {
      setState(() {
        setDraft(null);
      });
    }
  }

  Future<AntigravityInstallationsReport?> _probeAntigravityInstallations(
    Future<LocalClaudeStatus?> statusFuture,
  ) async {
    if (kIsWeb) return null;
    if (widget.antigravityInstallations case final custom?) {
      return custom();
    }
    if (widget.statusProbe != null || widget.antigravityStatus != null) {
      return null;
    }
    await statusFuture;
    return LocalAntigravity.lastInstallationsReport ??
        await LocalAntigravity.detectInstallations();
  }

  Future<LocalClaudeStatus?> _probeStatus(_KernelSpec spec) {
    if (kIsWeb) return Future.value(null);
    if (widget.statusProbe case final custom?) {
      return custom(spec.id);
    }
    if (spec.id == antigravityBuiltinProviderId &&
        widget.antigravityStatus != null) {
      return widget.antigravityStatus!();
    }
    return spec.defaultStatus();
  }

  Future<String?> _probeDataDir(_KernelSpec spec) {
    if (kIsWeb) return Future.value(null);
    if (widget.dataDirLookup case final custom?) {
      return custom(spec.id);
    }
    return spec.defaultDataDir();
  }

  void _refreshStatus(_KernelSpec spec, {bool notify = true}) {
    final future = _probeStatus(spec);
    _statusFutures[spec.id] = future;
    if (spec.id == antigravityBuiltinProviderId) {
      _antigravityInstallationsFuture = _probeAntigravityInstallations(future);
    }
    _checking[spec.id] = true;
    if (notify && mounted) setState(() {});
    unawaited(
      future.whenComplete(() {
        if (!mounted || !identical(_statusFutures[spec.id], future)) return;
        setState(() => _checking[spec.id] = false);
      }),
    );
  }

  Future<void> _pickExecutable(_KernelSpec spec) async {
    String? picked;
    if (widget.pickExecutable case final custom?) {
      picked = await custom();
    } else {
      final files = await WindowControls.pickOpenFiles(multiple: false);
      picked = files.firstOrNull;
    }
    if (!mounted || picked == null || picked.trim().isEmpty) return;
    await _setPath(spec, picked);
  }

  Future<void> _reveal(String path, {required bool isFolder}) async {
    if (widget.revealPath case final custom?) {
      await custom(path);
      return;
    }
    if (isFolder) {
      await DataDirectoryPage.revealFolder(path);
    } else {
      await WindowControls.revealInFileManager(path);
    }
  }

  Future<void> _installCli(_KernelSpec spec) async {
    if (!spec.canAutoInstall) return;
    final l10n = context.l10n;
    setState(() {
      _installing[spec.id] = true;
      _feedback[spec.id] = null;
      _feedbackError[spec.id] = false;
    });
    try {
      await (widget.installCodeBuddy ?? LocalCodeBuddy.install)();
      if (!mounted) return;
      setState(() {
        _installing[spec.id] = false;
        _feedback[spec.id] = l10n.kernelsInstallDone(spec.label);
        _feedbackError[spec.id] = false;
      });
      _refreshStatus(spec);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _installing[spec.id] = false;
        _feedback[spec.id] = '$error';
        _feedbackError[spec.id] = true;
      });
    }
  }

  Future<void> _updateAntigravityCli(_KernelSpec spec) async {
    final l10n = context.l10n;
    setState(() {
      _updating[spec.id] = true;
      _feedback[spec.id] = null;
      _feedbackError[spec.id] = false;
    });
    try {
      final result =
          await (widget.updateAntigravity ?? LocalAntigravity.updateCli)();
      if (!mounted) return;
      final prev = result.previousVersion?.trim();
      final next = result.updatedVersion?.trim();
      final message = (prev != null && next != null && prev != next)
          ? l10n.kernelsUpdateToVersion(prev, next)
          : (next != null && next.isNotEmpty)
          ? l10n.kernelsUpdateUpToDate(next)
          : l10n.kernelsUpdateDone(spec.label);
      setState(() {
        _updating[spec.id] = false;
        _feedback[spec.id] = message;
        _feedbackError[spec.id] = false;
      });
      _refreshStatus(spec);
    } on Object catch (error) {
      if (!mounted) return;
      final message = switch (error) {
        ClaudeUnavailable(:final message, :final detail?)
            when detail.trim().isNotEmpty =>
          '$message: ${detail.trim()}',
        ClaudeUnavailable(:final message) => message,
        _ => '$error',
      };
      setState(() {
        _updating[spec.id] = false;
        _feedback[spec.id] = message;
        _feedbackError[spec.id] = true;
      });
    }
  }

  Future<void> _stopKernel(String kernelId) async {
    await KernelRuntime.instance.stopKernel(kernelId);
    if (mounted) setState(() {});
  }

  Future<void> _stopAll() async {
    setState(() => _stoppingAll = true);
    try {
      await KernelRuntime.instance.stopAll();
    } finally {
      if (mounted) setState(() => _stoppingAll = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ?widget.settings,
        ?KernelSettings.changes,
        KernelRuntime.instance,
      ]),
      builder: (context, _) {
        final disabled = _disabledKernels;
        final enabledSpecs = [
          for (final spec in _kernelSpecs)
            if (!disabled.contains(spec.id)) spec,
        ];
        final currentDefault = _defaultKernel;
        final defaultLabel = switch (currentDefault) {
          final id? =>
            enabledSpecs.where((s) => s.id == id).firstOrNull?.label ??
                l10n.kernelsDefaultLastUsed,
          null => l10n.kernelsDefaultLastUsed,
        };
        final core = _claudeCore;
        final coreLabel = switch (core) {
          ClaudeCore.antigravity => 'Antigravity CLI',
          ClaudeCore.builtin => l10n.generalSettingsClaudeCoreBuiltin,
        };
        final totalActive = KernelRuntime.instance.totalActiveCount;

        return SettingsPage(
          title: l10n.settingsSectionKernels,
          description: l10n.kernelsSettingsDescription,
          children: [
            SettingsGroup(
              title: l10n.kernelsStartupGroup,
              children: [
                SettingsRow(
                  label: l10n.kernelsDefaultKernel,
                  description: l10n.kernelsDefaultKernelDescription,
                  trailing: SettingsDropdown(
                    current: defaultLabel,
                    width: 210,
                    semanticLabel: '${l10n.kernelsDefaultKernel}: $defaultLabel',
                    entries: () => [
                      IdeMenuAction(
                        l10n.kernelsDefaultLastUsed,
                        checked: currentDefault == null,
                        onSelected: () => unawaited(_setDefaultKernel(null)),
                      ),
                      const IdeMenuSeparator(),
                      for (final spec in enabledSpecs)
                        IdeMenuAction(
                          spec.label,
                          checked: currentDefault == spec.id,
                          onSelected: () =>
                              unawaited(_setDefaultKernel(spec.id)),
                        ),
                    ],
                  ),
                ),
                SettingsRow(
                  label: l10n.kernelsCoreModeLabel,
                  description: l10n.generalSettingsClaudeCoreDescription,
                  trailing: SettingsDropdown(
                    current: coreLabel,
                    width: 210,
                    semanticLabel: '${l10n.kernelsCoreModeLabel}: $coreLabel',
                    entries: () => [
                      IdeMenuAction(
                        'Antigravity CLI',
                        checked: core == ClaudeCore.antigravity,
                        onSelected: () =>
                            unawaited(_setCore(ClaudeCore.antigravity)),
                      ),
                      IdeMenuAction(
                        l10n.generalSettingsClaudeCoreBuiltin,
                        checked: core == ClaudeCore.builtin,
                        onSelected: () =>
                            unawaited(_setCore(ClaudeCore.builtin)),
                      ),
                    ],
                  ),
                ),
                SettingsSwitchRow(
                  label: l10n.kernelsPrewarmLabel,
                  description: l10n.kernelsPrewarmDescription,
                  value: _prewarmOnStartup,
                  onChanged: (on) => unawaited(_setPrewarm(on)),
                ),
                SettingsSwitchRow(
                  label: l10n.kernelsKeepAliveLabel,
                  description: l10n.kernelsKeepAliveDescription,
                  value: _keepAlive,
                  onChanged: (on) => unawaited(_setKeepAlive(on)),
                ),
                if (!kIsWeb)
                  SettingsRow(
                    label: l10n.kernelsActiveProcessesLabel,
                    description: totalActive > 0
                        ? l10n.kernelsActiveProcessesCount(totalActive)
                        : l10n.kernelsActiveProcessesNone,
                    trailing: IdeButton(
                      label: l10n.kernelsStopAllButton,
                      secondary: true,
                      spinning: _stoppingAll,
                      onPressed: totalActive == 0 || _stoppingAll
                          ? null
                          : () => unawaited(_stopAll()),
                    ),
                  ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 0, 4, 8),
                    child: Row(
                      children: [
                        Text(
                          l10n.kernelsBuiltInGroup,
                          style: SettingsText.heading,
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: SettingsColors.hover,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: SettingsColors.stroke,
                              width: 0.75,
                            ),
                          ),
                          child: Text(
                            '${enabledSpecs.length}/${_kernelSpecs.length}',
                            style: SettingsText.headingDescription.copyWith(
                              fontSize: 10.5,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (final (index, spec) in _kernelSpecs.indexed) ...[
                    if (index > 0) const SizedBox(height: 12),
                    _buildKernelCard(
                      context,
                      spec,
                      enabled: _isEnabled(spec.id),
                      canDisable:
                          enabledSpecs.length > 1 || !_isEnabled(spec.id),
                      collapsed: _collapsedKernels.contains(spec.id),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildKernelCard(
    BuildContext context,
    _KernelSpec spec, {
    required bool enabled,
    required bool canDisable,
    required bool collapsed,
  }) {
    final l10n = context.l10n;
    final configuredPath = _configuredPath(spec);
    final activeCount = KernelRuntime.instance.activeCount(spec.id);
    final checking = _checking[spec.id] == true;
    final installing = _installing[spec.id] == true;
    final updating = _updating[spec.id] == true;
    final isAntigravity = spec.id == antigravityBuiltinProviderId;
    final acpActive = isAntigravity && _antigravityUseAcp;
    final feedback = _feedback[spec.id];
    final feedbackError = _feedbackError[spec.id] == true;
    final canPick =
        !kIsWeb && (widget.pickExecutable != null || WindowControls.canPickFiles);
    final canReveal =
        !kIsWeb &&
        (widget.revealPath != null || DataDirectoryPage.canReveal);
    final openAccounts = switch ((
      spec.accountsSection,
      SettingsOpener.maybeOf(context),
    )) {
      (final section?, final opener?) => () => opener(section),
      _ => null,
    };

    return SettingsCard(
      children: [
        FutureBuilder<LocalClaudeStatus?>(
          future: _statusFutures[spec.id],
          builder: (context, snapshot) {
            final status = snapshot.data;
            final dotColor = !enabled
                ? SettingsColors.textQuaternary
                : switch (status) {
                    LocalClaudeFound() => AppColors.added,
                    LocalClaudeMissing() => AppColors.caution,
                    LocalClaudeFailed() => themeColors['errorForeground'],
                    null => SettingsColors.textQuaternary,
                  };
            final statusBadge = !enabled
                ? null
                : switch (status) {
                    LocalClaudeFound(:final version?) => version,
                    _ => null,
                  };
            final statusColor = !enabled
                ? null
                : switch (status) {
                    LocalClaudeFound() => AppColors.added,
                    LocalClaudeMissing() => AppColors.caution,
                    LocalClaudeFailed() => themeColors['errorForeground'],
                    null => null,
                  };
            return _KernelHeaderRow(
              spec: spec,
              dotColor: dotColor,
              versionBadge: statusBadge,
              versionColor: statusColor,
              extraTag: acpActive ? 'ACP' : null,
              extraTagColor: AppColors.caution,
              activeCount: activeCount,
              enabled: enabled,
              canDisable: canDisable,
              collapsed: collapsed,
              onToggleCollapse: () => _toggleKernelCard(spec.id),
              onEnabled: (v) => unawaited(_setKernelEnabled(spec, v)),
              onManageAccounts: openAccounts,
            );
          },
        ),
        if (!collapsed && !kIsWeb)
          SettingsRow(
            label: l10n.kernelsExecutableLabel,
            description: l10n.kernelsExecutableDescription(spec.commandHint),
            trailing: SettingsTextField(
              value: configuredPath ?? '',
              hint: spec.pathPlaceholder,
              semanticLabel: '${spec.label} ${l10n.kernelsExecutableLabel}',
              width: 240,
              onSubmitted: (value) => unawaited(_setPath(spec, value)),
            ),
            below: [
              FutureBuilder<LocalClaudeStatus?>(
                future: _statusFutures[spec.id],
                builder: (context, snapshot) {
                  final data = snapshot.data;
                  final loading =
                      checking ||
                      snapshot.connectionState != ConnectionState.done;
                  final (text, isError) = switch (data) {
                    _ when loading => (l10n.claudePathChecking, false),
                    LocalClaudeFound(:final path, :final version?) => (
                      l10n.claudePathInUse(path, version),
                      false,
                    ),
                    LocalClaudeFound(:final path) => (
                      l10n.claudePathInUseUnknown(path),
                      false,
                    ),
                    LocalClaudeMissing() => (
                      l10n.kernelsMissingHint(
                        spec.label,
                        spec.installCommand ?? spec.commandHint,
                      ),
                      false,
                    ),
                    LocalClaudeFailed(:final message) => (message, true),
                    null => ('', false),
                  };
                  final resolvedExe = data is LocalClaudeFound
                      ? data.path
                      : null;
                  final isMissing = data is LocalClaudeMissing;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (text.isNotEmpty)
                        _KernelPathStrip(text: text, isError: isError),
                      if (isAntigravity && !loading && data is LocalClaudeFound)
                        FutureBuilder<AntigravityInstallationsReport?>(
                          future: _antigravityInstallationsFuture,
                          builder: (context, installSnap) {
                            final report = installSnap.data;
                            if (report == null ||
                                report.configuredPathMissing ||
                                report.duplicateInstallations.isEmpty) {
                              return const SizedBox.shrink();
                            }
                            final paths = report.duplicateInstallations
                                .map((d) => d.displayLabel)
                                .join(' · ');
                            final hasShadow = report.duplicateInstallations.any(
                              (d) => d.shadowsSelected,
                            );
                            final notice = hasShadow
                                ? '${l10n.kernelsDuplicateBinariesNotice(paths)} ${l10n.kernelsDuplicateShadowHint}'
                                : l10n.kernelsDuplicateBinariesNotice(paths);
                            return Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: _KernelNoticeStrip(text: notice),
                            );
                          },
                        ),
                      if (feedback != null && feedback.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        _KernelFeedbackStrip(
                          text: feedback,
                          isError: feedbackError,
                        ),
                      ],
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          if (canPick)
                            IdeButton(
                              label: l10n.kernelsBrowseButton,
                              icon: Codicons.folderOpened,
                              secondary: true,
                              onPressed: () => unawaited(_pickExecutable(spec)),
                            ),
                          IdeButton(
                            label: l10n.kernelsRefreshButton,
                            icon: Codicons.refresh,
                            secondary: true,
                            spinning: checking,
                            onPressed: checking
                                ? null
                                : () => _refreshStatus(spec),
                          ),
                          if (canReveal && resolvedExe != null)
                            IdeButton(
                              label: l10n.kernelsRevealButton,
                              icon: Codicons.goToFile,
                              secondary: true,
                              onPressed: () => unawaited(
                                _reveal(resolvedExe, isFolder: false),
                              ),
                            ),
                          if (configuredPath != null &&
                              configuredPath.isNotEmpty)
                            IdeButton(
                              label: l10n.kernelsResetAutoButton,
                              icon: Codicons.discard,
                              secondary: true,
                              onPressed: () => unawaited(_setPath(spec, '')),
                            ),
                          if (isAntigravity && (resolvedExe != null || updating))
                            IdeButton(
                              label: updating
                                  ? l10n.kernelsUpdatingButton
                                  : l10n.kernelsUpdateButton,
                              icon: Codicons.arrowUp,
                              secondary: true,
                              spinning: updating,
                              onPressed: updating || checking
                                  ? null
                                  : () => unawaited(_updateAntigravityCli(spec)),
                            ),
                          if (spec.canAutoInstall && isMissing)
                            IdeButton(
                              label: installing
                                  ? l10n.kernelsInstallingButton
                                  : l10n.kernelsInstallButton,
                              icon: Codicons.cloudDownload,
                              spinning: installing,
                              onPressed: installing
                                  ? null
                                  : () => unawaited(_installCli(spec)),
                            ),
                          if (activeCount > 0)
                            IdeButton(
                              label: l10n.kernelsStopButton(activeCount),
                              icon: Codicons.debugStop,
                              secondary: true,
                              onPressed: () => unawaited(_stopKernel(spec.id)),
                            ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        if (!collapsed && !kIsWeb)
          FutureBuilder<String?>(
            future: _dataDirFutures[spec.id],
            builder: (context, snapshot) {
              final dirPath = snapshot.data;
              final exists = dirPath != null && Directory(dirPath).existsSync();
              return SettingsRow(
                label: l10n.kernelsDataDirLabel,
                below: [
                  if (dirPath != null && dirPath.isNotEmpty)
                    _KernelPathStrip(text: dirPath),
                  if (dirPath != null && !exists)
                    Text(
                      l10n.kernelsDataDirMissing,
                      style: SettingsText.description,
                    ),
                ],
                trailing: canReveal && dirPath != null
                    ? IdeButton(
                        label: l10n.kernelsOpenFolderButton,
                        icon: Codicons.folder,
                        secondary: true,
                        onPressed: exists
                            ? () => unawaited(_reveal(dirPath, isFolder: true))
                            : null,
                      )
                    : null,
              );
            },
          ),
        if (!collapsed)
          SettingsRow(
            label: l10n.kernelsExtraArgsLabel,
            description: l10n.kernelsExtraArgsDescription,
            trailing: SettingsTextField(
              value: _extraArgs(spec.id),
              hint: l10n.kernelsExtraArgsHint,
              semanticLabel: '${spec.label} ${l10n.kernelsExtraArgsLabel}',
              width: 240,
              onSubmitted: (value) => unawaited(_setExtraArgs(spec, value)),
            ),
          ),
        if (!collapsed && isAntigravity) ...[
          SettingsSwitchRow(
            label: l10n.kernelsAcpBackendLabel,
            description: l10n.kernelsAcpBackendDescription,
            value: _antigravityUseAcp,
            onChanged: (on) => unawaited(_setAntigravityUseAcp(on)),
          ),
          SettingsRow(
            label: l10n.kernelsMaxApiRetriesLabel,
            description: l10n.kernelsMaxApiRetriesDescription,
            trailing: SettingsTextField(
              value: _retriesDraft ?? (_antigravityMaxApiRetries?.toString() ?? ''),
              hint: l10n.kernelsCliDefaultHint,
              semanticLabel: '${spec.label} ${l10n.kernelsMaxApiRetriesLabel}',
              width: 130,
              onSubmitted: (value) => unawaited(
                _setAntigravityOptionalInt(
                  key: KernelSettings.antigravityMaxApiRetriesKey,
                  saveFallback: KernelSettings.saveAntigravityMaxApiRetries,
                  raw: value,
                  setDraft: (draft) => _retriesDraft = draft,
                  setError: (err) => _retriesError = err,
                ),
              ),
            ),
            below: [
              if (_retriesError case final err?)
                Text(
                  err,
                  style: SettingsText.description.copyWith(
                    color: themeColors['errorForeground'],
                  ),
                ),
            ],
          ),
          SettingsRow(
            label: l10n.kernelsBgIdleNudgeLabel,
            description: l10n.kernelsBgIdleNudgeDescription,
            trailing: SettingsTextField(
              value: _nudgeDraft ??
                  (_antigravityBgIdleNudgeSeconds?.toString() ?? ''),
              hint: l10n.kernelsCliDefaultHint,
              semanticLabel: '${spec.label} ${l10n.kernelsBgIdleNudgeLabel}',
              width: 130,
              onSubmitted: (value) => unawaited(
                _setAntigravityOptionalInt(
                  key: KernelSettings.antigravityBgIdleNudgeSecondsKey,
                  saveFallback:
                      KernelSettings.saveAntigravityBgIdleNudgeSeconds,
                  raw: value,
                  setDraft: (draft) => _nudgeDraft = draft,
                  setError: (err) => _nudgeError = err,
                ),
              ),
            ),
            below: [
              if (_nudgeError case final err?)
                Text(
                  err,
                  style: SettingsText.description.copyWith(
                    color: themeColors['errorForeground'],
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

class _KernelHeaderRow extends StatelessWidget {
  const _KernelHeaderRow({
    required this.spec,
    required this.dotColor,
    required this.versionBadge,
    required this.versionColor,
    this.extraTag,
    this.extraTagColor,
    required this.activeCount,
    required this.enabled,
    required this.canDisable,
    required this.collapsed,
    required this.onToggleCollapse,
    required this.onEnabled,
    this.onManageAccounts,
  });

  final _KernelSpec spec;
  final Color dotColor;
  final String? versionBadge;
  final Color? versionColor;
  final String? extraTag;
  final Color? extraTagColor;
  final int activeCount;
  final bool enabled;
  final bool canDisable;
  final bool collapsed;
  final VoidCallback onToggleCollapse;
  final ValueChanged<bool> onEnabled;
  final VoidCallback? onManageAccounts;

  Color _accentForKernel() => switch (spec.id) {
    antigravityBuiltinProviderId => const Color(0xFF6E8EF5),
    codebuddyBuiltinProviderId => const Color(0xFF0EA5E9),
    claudeCodeKernelId => const Color(0xFFD98B5F),
    codexKernelId => const Color(0xFF56B87B),
    _ => SettingsColors.textSecondary,
  };

  Widget _buildIcon(Color tint) => switch (spec.id) {
    antigravityBuiltinProviderId => BrandLogo(
      'google',
      size: 15,
      color: tint,
    ),
    claudeCodeKernelId => BrandLogo(
      'claude',
      size: 15,
      color: tint,
    ),
    codexKernelId => BrandLogo(
      'openai',
      size: 15,
      color: tint,
    ),
    codebuddyBuiltinProviderId => Icon(
      Icons.auto_awesome_rounded,
      size: 15,
      color: tint,
    ),
    _ => Icon(Codicons.chip, size: 15, color: tint),
  };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final descriptor = KernelRegistry.all
        .where((k) => k.id == spec.id)
        .firstOrNull;
    final tint = _accentForKernel();
    final switchControl = SettingsSwitch(
      value: enabled,
      enabled: canDisable,
      semanticLabel: '${spec.label} ${l10n.kernelsEnabledLabel}',
      onChanged: onEnabled,
    );

    final collapsibleLead = Expanded(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggleCollapse,
          child: Row(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: tint.withValues(alpha: enabled ? 0.12 : 0.05),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: tint.withValues(alpha: enabled ? 0.28 : 0.12),
                        width: 0.75,
                      ),
                    ),
                    child: Center(
                      child: _buildIcon(
                        enabled ? tint : SettingsColors.textQuaternary,
                      ),
                    ),
                  ),
                  Positioned(
                    right: -2,
                    bottom: -2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: dotColor,
                        border: Border.all(
                          color: SettingsColors.card,
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          spec.label,
                          style: SettingsText.label.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        _KernelTag(spec.commandHint),
                        if (versionBadge case final version?)
                          _KernelTag(version, color: versionColor),
                        if (extraTag case final tag?)
                          _KernelTag(tag, color: extraTagColor),
                        if (activeCount > 0)
                          _KernelTag(
                            l10n.kernelsRunningBadge(activeCount),
                            color: AppColors.added,
                          ),
                      ],
                    ),
                    if (descriptor != null &&
                        descriptor.description.isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        descriptor.description,
                        style: SettingsText.description,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          collapsibleLead,
          if (onManageAccounts case final openAccounts?) ...[
            const SizedBox(width: 8),
            IdeButton(
              label: l10n.kernelsManageAccountsButton,
              icon: Codicons.account,
              secondary: true,
              onPressed: openAccounts,
            ),
          ],
          const SizedBox(width: 10),
          if (!canDisable)
            IdeHover(
              message: l10n.kernelsEnabledLastGuard,
              child: switchControl,
            )
          else
            switchControl,
          const SizedBox(width: 8),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onToggleCollapse,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  collapsed ? Codicons.chevronRight : Codicons.chevronDown,
                  size: 13,
                  color: SettingsColors.iconTertiary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _KernelPathStrip extends StatelessWidget {
  const _KernelPathStrip({required this.text, this.isError = false});

  final String text;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final errColor = themeColors['errorForeground'];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: isError
            ? errColor.withValues(alpha: 0.08)
            : SettingsColors.hover,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: isError
              ? errColor.withValues(alpha: 0.35)
              : SettingsColors.stroke,
          width: 0.75,
        ),
      ),
      child: SelectableText(
        text,
        style: isError
            ? SettingsText.path.copyWith(color: errColor)
            : SettingsText.path,
      ),
    );
  }
}

class _KernelNoticeStrip extends StatelessWidget {
  const _KernelNoticeStrip({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final accent = AppColors.caution;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: accent.withValues(alpha: 0.35),
          width: 0.75,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 6),
            child: Icon(Codicons.warning, size: 13, color: accent),
          ),
          Expanded(
            child: SelectableText(
              text,
              style: SettingsText.description.copyWith(color: accent),
            ),
          ),
        ],
      ),
    );
  }
}

class _KernelFeedbackStrip extends StatelessWidget {
  const _KernelFeedbackStrip({required this.text, this.isError = false});

  final String text;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final accent = isError ? themeColors['errorForeground'] : AppColors.added;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: accent.withValues(alpha: 0.32),
          width: 0.75,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 6),
            child: Icon(
              isError ? Codicons.error : Codicons.check,
              size: 13,
              color: accent,
            ),
          ),
          Expanded(
            child: SelectableText(
              text,
              style: SettingsText.description.copyWith(color: accent),
            ),
          ),
        ],
      ),
    );
  }
}

class _KernelTag extends StatelessWidget {
  const _KernelTag(this.text, {this.color});

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final accent = color;
    final fg = accent ?? SettingsColors.textSecondary;
    final bg = accent != null
        ? accent.withValues(alpha: 0.13)
        : SettingsColors.hover;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: accent != null
              ? accent.withValues(alpha: 0.32)
              : SettingsColors.stroke,
          width: 0.75,
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: fg,
          fontSize: 10.5,
          height: 1.25,
          fontFamily: AppFonts.mono,
          fontFamilyFallback: AppFonts.monoFallbacks,
        ),
      ),
    );
  }
}
