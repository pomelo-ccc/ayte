import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_cli_transport.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:baocode/kernel/codebuddy/codebuddy_cli.dart';
import 'package:baocode/kernel/codex/codex_process_transport.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_registry.dart';
import 'package:baocode/kernel/kernel_settings.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeAgentKernel implements AgentKernel {
  _FakeAgentKernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  final StreamController<KernelEvent> _events = StreamController.broadcast();
  int prepareCalls = 0;
  int releaseCalls = 0;
  int disposeCalls = 0;

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  String? get sessionId => null;

  @override
  Future<void> get stopped => Future.value();

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void dispose() {
    disposeCalls++;
    unawaited(_events.close());
  }

  @override
  void prepare() => prepareCalls++;

  @override
  void release() => releaseCalls++;

  @override
  void restart() {}

  @override
  void send(KernelTurn turn) {}
}

class _StubTransport implements ClaudeCodeTransport {
  final StreamController<Map<String, Object?>> _messages =
      StreamController.broadcast();

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<void> get exited => Future.value();

  @override
  void write(Map<String, Object?> message) {}

  @override
  void close() {
    unawaited(_messages.close());
  }
}

class _EmptyCatalog implements SessionCatalog {
  const _EmptyCatalog();

  @override
  Future<List<ProjectRecord>> projects() async => const [];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => const [];

  @override
  Future<void> delete(String id) async {}
}

void main() {
  tearDown(() {
    KernelSettings.disabled = () => const {};
    KernelSettings.defaultKernel = () => null;
    KernelSettings.keepAlive = () => false;
    KernelSettings.prewarmOnStartup = () => false;
    KernelSettings.extraArgsMap = () => const {};
    KernelSettings.antigravityUseAcp = () => false;
    KernelSettings.antigravityMaxApiRetries = () => null;
    KernelSettings.antigravityBgIdleNudgeSeconds = () => null;
    KernelSettings.changes = null;
    ClaudeCodePathSetting.current = () => null;
    CodexPathSetting.current = () => null;
    CodeBuddyPathSetting.current = () => null;
    ClaudeEnvironment.use(null);
  });

  group('KernelSettings parsing and CLI argument splitting', () {
    test('parses disabled kernels, default kernel, booleans, and extra args', () {
      expect(
        KernelSettings.parseDisabled([' codex ', '', 'claude-code', 42]),
        {'codex', 'claude-code'},
      );
      expect(KernelSettings.toDisabledJson({'codex', 'agy'}), ['agy', 'codex']);
      expect(KernelSettings.toDisabledJson({}), isNull);

      expect(KernelSettings.parseDefaultKernel('last'), isNull);
      expect(KernelSettings.parseDefaultKernel('  '), isNull);
      expect(KernelSettings.parseDefaultKernel(' codex '), 'codex');
      expect(KernelSettings.toDefaultJson('last'), isNull);
      expect(KernelSettings.toDefaultJson('codex'), 'codex');

      expect(KernelSettings.parseBool(true), isTrue);
      expect(KernelSettings.parseBool('true'), isFalse);

      expect(
        KernelSettings.parseExtraArgsMap({
          'codex': ' -c foo="bar" ',
          'empty': '   ',
          'bad': 123,
        }),
        {'codex': '-c foo="bar"'},
      );
      expect(KernelSettings.toExtraArgsJson({'codex': '  '}), isNull);
    });

    test('splitCliArgs preserves quoted arguments and escaped characters', () {
      expect(KernelSettings.splitCliArgs(''), isEmpty);
      expect(
        KernelSettings.splitCliArgs(
          r'''--flag "hello world" --single='a b' escaped\ arg''',
        ),
        ['--flag', 'hello world', '--single=a b', 'escaped arg'],
      );
    });

    test('parses optional non-negative integers and Antigravity env overrides', () {
      expect(KernelSettings.antigravityUseAcp(), isFalse);
      expect(KernelSettings.antigravityMaxApiRetries(), isNull);
      expect(KernelSettings.antigravityBgIdleNudgeSeconds(), isNull);

      expect(KernelSettings.parseOptionalInt(null), isNull);
      expect(KernelSettings.parseOptionalInt(''), isNull);
      expect(KernelSettings.parseOptionalInt('  '), isNull);
      expect(KernelSettings.parseOptionalInt('abc'), isNull);
      expect(KernelSettings.parseOptionalInt(-1), isNull);
      expect(KernelSettings.parseOptionalInt('-3'), isNull);
      expect(KernelSettings.parseOptionalInt(1.5), isNull);
      expect(KernelSettings.parseOptionalInt(true), isNull);

      expect(KernelSettings.parseOptionalInt(0), 0);
      expect(KernelSettings.parseOptionalInt(' 5 '), 5);
      expect(KernelSettings.parseOptionalInt(30.0), 30);

      expect(KernelSettings.toOptionalIntJson(null), isNull);
      expect(KernelSettings.toOptionalIntJson(-1), isNull);
      expect(KernelSettings.toOptionalIntJson(0), 0);
      expect(KernelSettings.toOptionalIntJson(45), 45);

      expect(KernelSettings.antigravityEnvOverrides(), isEmpty);
      KernelSettings.antigravityMaxApiRetries = () => 4;
      KernelSettings.antigravityBgIdleNudgeSeconds = () => 90;
      expect(KernelSettings.antigravityEnvOverrides(), {
        'AGY_CLI_MODEL_API_MAX_RETRIES': '4',
        'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '90',
      });
    });
  });

  group('KernelCliProbe & custom path settings', () {
    test('defaultDataDirectory resolves kernel config directories accurately', () {
      final env = {
        'HOME': '/Users/tester',
        'CODEX_HOME': '/custom/codex-home',
        'CLAUDE_CONFIG_DIR': '/custom/claude-dir',
      };
      expect(
        KernelCliProbe.defaultDataDirectory('antigravity-cli', env),
        p.join('/Users/tester', '.gemini', 'antigravity-cli'),
      );
      expect(
        KernelCliProbe.defaultDataDirectory('codebuddy-cli', env),
        p.join('/Users/tester', '.codebuddy'),
      );
      expect(
        KernelCliProbe.defaultDataDirectory('claude-code', env),
        '/custom/claude-dir',
      );
      expect(
        KernelCliProbe.defaultDataDirectory('codex', env),
        '/custom/codex-home',
      );
    });

    test(
      'ClaudeCodePathSetting, CodexPathSetting, and CodeBuddyPathSetting control probe & status',
      () async {
        final temp = await Directory.systemTemp.createTemp('ayte-kernel-paths-');
        addTearDown(() => temp.delete(recursive: true));

        final emptyBin = Directory(p.join(temp.path, 'empty'))..createSync();
        ClaudeEnvironment.use({
          'HOME': temp.path,
          'USERPROFILE': temp.path,
          'PATH': emptyBin.path,
        });

        String writeVersionScript(String name, String versionText) {
          if (Platform.isWindows) {
            final file = File(p.join(temp.path, '$name.cmd'));
            file.writeAsStringSync('@echo off\r\necho $versionText\r\n');
            return file.path;
          }
          final file = File(p.join(temp.path, name));
          file.writeAsStringSync('#!/bin/sh\necho "$versionText"\n');
          Process.runSync('chmod', ['+x', file.path]);
          return file.path;
        }

        final claudeBin = writeVersionScript('custom-claude', '2.1.0 (Claude)');
        final codexBin = writeVersionScript('custom-codex', 'codex-cli 0.99.0');
        final cbBin = writeVersionScript('custom-cb', 'codebuddy 3.0.1');

        // Custom paths resolve and report version via status().
        ClaudeCodePathSetting.current = () => claudeBin;
        CodexPathSetting.current = () => codexBin;
        CodeBuddyPathSetting.current = () => cbBin;

        final claudeStatus = await LocalClaudeCli.status();
        final codexStatus = await LocalCodex.status();
        final cbStatus = await LocalCodeBuddy.status();

        expect(claudeStatus, isA<LocalClaudeFound>());
        final foundClaude = claudeStatus! as LocalClaudeFound;
        expect(foundClaude.path, claudeBin);
        expect(foundClaude.version, '2.1.0 (Claude)');

        expect(codexStatus, isA<LocalClaudeFound>());
        final foundCodex = codexStatus! as LocalClaudeFound;
        expect(foundCodex.path, codexBin);
        expect(foundCodex.version, 'codex-cli 0.99.0');

        expect(cbStatus, isA<LocalClaudeFound>());
        final foundCb = cbStatus! as LocalClaudeFound;
        expect(foundCb.path, cbBin);
        expect(foundCb.version, 'codebuddy 3.0.1');

        // Invalid custom path fails clearly instead of falling back to PATH.
        final missingPath = p.join(temp.path, 'does-not-exist');
        ClaudeCodePathSetting.current = () => missingPath;
        CodexPathSetting.current = () => missingPath;
        CodeBuddyPathSetting.current = () => missingPath;

        expect(await LocalClaudeCli.status(), isA<LocalClaudeFailed>());
        expect(await LocalCodex.status(), isA<LocalClaudeFailed>());
        expect(await LocalCodeBuddy.status(), isA<LocalClaudeFailed>());
      },
    );
  });

  group('Workspace & ChatSession kernel management behavior', () {
    late Directory temp;
    late String projectDir;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('ayte-kernel-ws-');
      projectDir = p.join(temp.path, 'proj');
      Directory(projectDir).createSync(recursive: true);
    });

    tearDown(() {
      temp.deleteSync(recursive: true);
    });

    KernelDescriptor makeFakeKernel(
      String id,
      String label,
      List<_FakeAgentKernel> created,
    ) {
      late final KernelDescriptor descriptor;
      descriptor = KernelDescriptor(
        id: id,
        label: label,
        icon: Icons.terminal,
        description: label,
        create: (context) {
          final instance = _FakeAgentKernel(descriptor);
          created.add(instance);
          return instance;
        },
        catalog: const _EmptyCatalog(),
      );
      return descriptor;
    }

    test(
      'disabled kernels are excluded from selectableKernels & ChatSession.kernelChoice while pinned default overrides preferredKernel',
      () async {
        final created = <_FakeAgentKernel>[];
        final agy = makeFakeKernel('antigravity-cli', 'Antigravity', created);
        final cb = makeFakeKernel('codebuddy-cli', 'CodeBuddy', created);
        final codex = makeFakeKernel('codex', 'Codex', created);
        final notifier = ChangeNotifier();
        addTearDown(notifier.dispose);

        var disabled = <String>{'codebuddy-cli'};
        String? pinnedDefault = 'codex';
        KernelSettings.disabled = () => disabled;
        KernelSettings.defaultKernel = () => pinnedDefault;
        KernelSettings.changes = notifier;

        final workspace = Workspace(
          kernels: [agy, cb, codex],
          projects: [Project('proj', projectDir)],
          preferences: MemoryPreferenceStore(),
        );
        addTearDown(workspace.dispose);
        await workspace.load();

        expect(
          workspace.selectableKernels.map((k) => k.id).toList(),
          ['antigravity-cli', 'codex'],
        );
        expect(workspace.preferredKernel.id, 'codex');

        final thread = workspace.startAgent(Project('proj', projectDir));
        expect(thread.kernel.id, 'codex');
        expect(
          thread.session.kernelChoice!.options.map((o) => o.id).toList(),
          ['antigravity-cli', 'codex'],
        );

        // Switching to a disabled default falls back to an enabled kernel.
        pinnedDefault = 'codebuddy-cli';
        expect(workspace.preferredKernel.id, 'antigravity-cli');
      },
    );

    test('keepAlive prevents release() on ChatSession.detach() when enabled', () async {
      final created = <_FakeAgentKernel>[];
      final agy = makeFakeKernel('antigravity-cli', 'Antigravity', created);
      final codex = makeFakeKernel('codex', 'Codex', created);

      var keepAlive = false;
      KernelSettings.keepAlive = () => keepAlive;

      final session = ChatSession(
        kernel: agy,
        kernels: [agy, codex],
        historyCount: 0,
      );
      addTearDown(session.dispose);

      session.attach();
      expect(created.single.prepareCalls, 1);
      session.detach();
      await Future<void>.delayed(Duration.zero);
      expect(created.single.releaseCalls, 1);

      keepAlive = true;
      session.attach();
      session.detach();
      await Future<void>.delayed(Duration.zero);
      expect(created.single.releaseCalls, 1);
    });
  });

  test('KernelRuntime tracks active counts and stopAll notifies listeners', () async {
    var count = 2;
    var stopped = false;
    var notifications = 0;
    void listener() => notifications++;
    KernelRuntime.instance.addListener(listener);
    addTearDown(() => KernelRuntime.instance.removeListener(listener));

    KernelRuntime.instance.register(
      'codex',
      activeCount: () => count,
      stopAll: () async {
        stopped = true;
        count = 0;
      },
    );

    expect(KernelRuntime.instance.activeCount('codex'), 2);
    await KernelRuntime.instance.stopKernel('codex');
    expect(stopped, isTrue);
    expect(KernelRuntime.instance.activeCount('codex'), 0);
    expect(notifications, greaterThanOrEqualTo(1));
  });

  group('KernelRegistry.startAntigravityKernelSession', () {
    test(
      'routes between stream-json and ACP, injects AGY_CLI_* overrides, and keeps remote/custom/CodeBuddy intact',
      () async {
        final calls = <({String route, ClaudeLaunch launch})>[];
        Future<ClaudeCodeTransport> record(String route, ClaudeLaunch launch) async {
          calls.add((route: route, launch: launch));
          return _StubTransport();
        }

        KernelSettings.antigravityUseAcp = () => false;
        KernelSettings.antigravityMaxApiRetries = () => 6;
        KernelSettings.antigravityBgIdleNudgeSeconds = () => 90;

        // 1. Standard Antigravity launch with stream-json + AGY_CLI_* env overrides.
        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(
            cwd: '/local/repo',
            model: 'gemini-4-neon',
            userServers: true,
          ),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'default');
        expect(calls.last.launch.userServers, isTrue);
        expect(calls.last.launch.env, {
          'AGY_CLI_MODEL_API_MAX_RETRIES': '6',
          'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '90',
        });

        // 2. Local usage probe (model: null) with overrides routes directly to
        // startAntigravity instead of triggering startDartCore in startAntigravitySession.
        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(cwd: '/local/repo', persist: false),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'direct');
        expect(calls.last.launch.env, {
          'AGY_CLI_MODEL_API_MAX_RETRIES': '6',
          'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '90',
        });

        // 3. Experimental ACP switch routes both Antigravity models and usage
        // probes to startAntigravityAcpSession with AGY_CLI_* env overrides.
        KernelSettings.antigravityUseAcp = () => true;
        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(cwd: '/local/repo', model: 'gemini-4-neon'),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'acp');
        expect(calls.last.launch.env, {
          'AGY_CLI_MODEL_API_MAX_RETRIES': '6',
          'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '90',
        });

        // 4. External provider launch, CodeBuddy model, and remote SSH keep
        // default routing without ACP or injected overrides.
        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(
            cwd: '/local/repo',
            model: 'deepseek-chat',
            env: {'ANTHROPIC_BASE_URL': 'https://api.example.com'},
          ),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'default');
        expect(calls.last.launch.env, {
          'ANTHROPIC_BASE_URL': 'https://api.example.com',
        });

        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(
            cwd: '/local/repo',
            model: '@codebuddy-cli/glm-5.0',
          ),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'default');
        expect(calls.last.launch.env, isNull);

        await KernelRegistry.startAntigravityKernelSession(
          const ClaudeLaunch(
            cwd: 'ssh://devbox/repo',
            model: 'gemini-4-neon',
          ),
          startAcp: (l) => record('acp', l),
          startDirect: (l) => record('direct', l),
          startDefault: (l) => record('default', l),
        );
        expect(calls.last.route, 'default');
        expect(calls.last.launch.env, isNull);
      },
    );
  });
}
