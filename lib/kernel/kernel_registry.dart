import 'package:flutter/material.dart';

import 'agent_kernel.dart';
import 'antigravity/antigravity_acp_transport.dart'
    show startAntigravityAcpSession;
import 'antigravity/antigravity_catalog.dart';
import 'antigravity/antigravity_cli.dart' show antigravityBuiltinProviderId;
import 'antigravity/antigravity_transport.dart'
    show isAntigravityLaunch, startAntigravity;
import 'claude_code/claude_code_kernel.dart';
import 'claude_code/claude_code_transport.dart'
    show ClaudeCodeTransport, ClaudeLaunch, ClaudeTransportFactory;
import 'codebuddy/codebuddy_catalog.dart';
import 'codebuddy/codebuddy_cli.dart' show codebuddyBuiltinProviderId;
import 'codebuddy/codebuddy_transport.dart' show isCodeBuddyLaunch;
import 'codex/codex_catalog.dart';
import 'codex/codex_kernel.dart';
import 'codex/codex_process_transport.dart';
import 'kernel_settings.dart';
import '../remote/remote_claude.dart';
import '../remote/remote_location.dart';

/// Native kernel ids offered directly in Ayte.
const claudeCodeKernelId = 'claude-code';
const codexKernelId = 'codex';

/// The four native kernels directly selectable in Ayte:
/// Antigravity (`agy`), CodeBuddy (`codebuddy`), Claude Code (`claude`),
/// and Codex (`codex`).
abstract final class KernelRegistry {
  static const Set<String> _antigravityOverrideEnvKeys = {
    'AGY_CLI_MODEL_API_MAX_RETRIES',
    'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS',
  };

  static bool _isExternalProviderLaunch(ClaudeLaunch launch) {
    final env = launch.env;
    if (env == null || isAntigravityLaunch(launch)) return false;
    return env.keys.any((k) => !_antigravityOverrideEnvKeys.contains(k));
  }

  static ClaudeLaunch _withAntigravityEnv(
    ClaudeLaunch launch,
    Map<String, String> overrides,
  ) {
    if (overrides.isEmpty) return launch;
    return ClaudeLaunch(
      cwd: launch.cwd,
      resume: launch.resume,
      model: launch.model,
      permissionMode: launch.permissionMode,
      effort: launch.effort,
      thinking: launch.thinking,
      autocompact: launch.autocompact,
      autoModeDuringPlan: launch.autoModeDuringPlan,
      attribution: launch.attribution,
      persist: launch.persist,
      env: {...overrides, ...?launch.env},
      settingsPath: launch.settingsPath,
      directories: launch.directories,
      folderInstructions: launch.folderInstructions,
      readable: launch.readable,
      instructions: launch.instructions,
      ownPrompt: launch.ownPrompt,
      models: launch.models,
      sdkServers: launch.sdkServers,
      tools: launch.tools,
      userServers: launch.userServers,
      allowed: launch.allowed,
      switches: launch.switches,
    );
  }

  /// Launches the Antigravity kernel, routing local `agy` sessions to
  /// `agy acp --stdio` when `KernelSettings.antigravityUseAcp` is enabled and
  /// injecting configured `AGY_CLI_*` resilience environment overrides while
  /// keeping remote SSH, CodeBuddy, and custom upstream launches intact.
  @visibleForTesting
  static Future<ClaudeCodeTransport> startAntigravityKernelSession(
    ClaudeLaunch launch, {
    bool? useAcp,
    Map<String, String>? envOverrides,
    ClaudeTransportFactory startAcp = startAntigravityAcpSession,
    ClaudeTransportFactory startDirect = startAntigravity,
    ClaudeTransportFactory startDefault = startAntigravitySession,
  }) {
    final isRemote = RemoteLocation.hostOf(launch.cwd) != null;
    if (isRemote ||
        isCodeBuddyLaunch(launch) ||
        _isExternalProviderLaunch(launch)) {
      return startDefault(launch);
    }
    final overrides = envOverrides ?? KernelSettings.antigravityEnvOverrides();
    final effective = _withAntigravityEnv(launch, overrides);
    if (useAcp ?? KernelSettings.antigravityUseAcp()) {
      return startAcp(effective);
    }
    // `startAntigravitySession` treats any non-Antigravity launch with
    // `launch.env != null` as a custom provider (`startDartCore`). Route local
    // default/usage-probe launches carrying only `AGY_CLI_*` overrides directly
    // to `startAntigravity` so they stay on `agy`.
    if (effective.env != null && !isAntigravityLaunch(effective)) {
      return startDirect(effective);
    }
    return startDefault(effective);
  }

  static final KernelDescriptor antigravity = KernelDescriptor(
    id: antigravityBuiltinProviderId,
    label: 'Antigravity',
    icon: Icons.rocket_launch_rounded,
    description: 'Google Antigravity CLI (agy)',
    create: (context) => ClaudeCodeKernel(
      antigravity,
      context,
      start: startAntigravityKernelSession,
      readHistory: readClaudeHistory,
      readHistoryPage: readClaudeHistoryPage,
      readGoal: readClaudeGoal,
      forkSession: forkClaudeSession,
      usageOffBy: () => claudeUsageOffByAt(context.cwd),
      rejectTooOld: rejectTooOldClaude,
    ),
    catalog: const AntigravityCatalog(),
  );

  static final KernelDescriptor codebuddy = KernelDescriptor(
    id: codebuddyBuiltinProviderId,
    label: 'CodeBuddy',
    icon: Icons.auto_awesome_rounded,
    description: 'Tencent CodeBuddy Code CLI (codebuddy)',
    create: (context) => ClaudeCodeKernel(
      codebuddy,
      context,
      start: startCodeBuddySession,
      readHistory: readClaudeHistory,
      readHistoryPage: readClaudeHistoryPage,
      readGoal: readClaudeGoal,
      forkSession: forkClaudeSession,
      usageOffBy: () => claudeUsageOffByAt(context.cwd),
      rejectTooOld: rejectTooOldClaude,
    ),
    catalog: const CodeBuddyCatalog(),
  );

  static final KernelDescriptor claudeCode = KernelDescriptor(
    id: claudeCodeKernelId,
    label: 'Claude Code',
    icon: Icons.terminal_rounded,
    description: 'Anthropic Claude Code CLI (claude)',
    create: (context) => ClaudeCodeKernel(
      claudeCode,
      context,
      start: startClaudeCliSession,
      readHistory: readClaudeHistory,
      readHistoryPage: readClaudeHistoryPage,
      readGoal: readClaudeGoal,
      forkSession: forkClaudeSession,
      usageOffBy: () => claudeUsageOffByAt(context.cwd),
      rejectTooOld: rejectTooOldClaude,
    ),
    catalog: const ClaudeCatalog(),
  );

  static final KernelDescriptor codex = KernelDescriptor(
    id: codexKernelId,
    label: 'Codex',
    icon: Icons.bolt_rounded,
    description: 'OpenAI Codex CLI (codex app-server)',
    create: (context) => CodexKernel(
      codex,
      ProcessCodexTransport(cwd: context.cwd),
      context: context,
      loadLocalCatalog: true,
    ),
    catalog: const CodexCatalog(),
  );

  static List<KernelDescriptor> _all = [
    antigravity,
    codebuddy,
    claudeCode,
    codex,
  ];

  static List<KernelDescriptor> get all => _all;

  /// Replaces the kernels on offer, e.g. with mock ones under test.
  static void use(List<KernelDescriptor> kernels) => _all = kernels;
}
