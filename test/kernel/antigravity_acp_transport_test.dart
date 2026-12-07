import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/antigravity/antigravity_account_models.dart';
import 'package:baocode/kernel/antigravity/antigravity_accounts.dart';
import 'package:baocode/kernel/antigravity/antigravity_acp_transport.dart';
import 'package:baocode/kernel/antigravity/antigravity_cli.dart'
    show antigravityBuiltinProviderId;
import 'package:baocode/kernel/antigravity/antigravity_transport.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../e2e/helpers/fake_cli_harness.dart';

void main() {
  group('AntigravityAcpTransport static helpers', () {
    test(
      'buildCliArguments emits acp --stdio, sandbox, permissions, dirs, and settings paths',
      () {
        final tmp = Directory.systemTemp.createTempSync('agy_acp_args_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final existingA = Directory(p.join(tmp.path, 'read_a'))..createSync();
        final existingB = Directory(p.join(tmp.path, 'img_root'))..createSync();
        final missingDir = p.join(tmp.path, 'does_not_exist');

        final argsDefault = AntigravityAcpTransport.buildCliArguments(
          permissionMode: 'default',
          sandbox: false,
          directories: [existingA.path],
          readable: [existingA.path, missingDir],
          tempImageRootDir: existingB.path,
          appDataDir: p.join(tmp.path, 'app_data'),
          geminiDir: p.join(tmp.path, 'gemini_dir'),
          includeKernelExtraArgs: false,
        );
        expect(argsDefault, [
          'acp',
          '--stdio',
          '--app-data-dir',
          p.join(tmp.path, 'app_data'),
          '--gemini-dir',
          p.join(tmp.path, 'gemini_dir'),
          '--add-dir',
          existingA.path,
          '--add-dir',
          existingB.path,
        ]);

        final argsBypass = AntigravityAcpTransport.buildCliArguments(
          permissionMode: 'bypassPermissions',
          environment: const {'AGY_ACP_SANDBOX': '1'},
          includeKernelExtraArgs: false,
        );
        expect(argsBypass, [
          'acp',
          '--stdio',
          '--sandbox',
          '--dangerously-skip-permissions',
        ]);

        final argsPlanManual = AntigravityAcpTransport.buildCliArguments(
          permissionMode: 'plan',
          autoApproveInPlan: false,
          includeKernelExtraArgs: false,
        );
        expect(argsPlanManual, ['acp', '--stdio']);

        final argsPlanAuto = AntigravityAcpTransport.buildCliArguments(
          permissionMode: 'plan',
          autoApproveInPlan: true,
          environment: const {
            'AGY_CLI_SANDBOX': '1',
            'AGY_CLI_APP_DATA_DIR': '/tmp/env-app-data',
            'AGY_CLI_GEMINI_DIR': '/tmp/env-gemini',
          },
          includeKernelExtraArgs: false,
        );
        expect(argsPlanAuto, [
          'acp',
          '--stdio',
          '--sandbox',
          '--dangerously-skip-permissions',
          '--app-data-dir',
          '/tmp/env-app-data',
          '--gemini-dir',
          '/tmp/env-gemini',
        ]);
      },
    );

    test(
      'buildProcessEnvironment merges overrides, gives launchEnv precedence, and computes auto-compact',
      () {
        final defaults = KernelSettings.antigravityEnvOverrides();
        final env = AntigravityAcpTransport.buildProcessEnvironment(
          baseEnvironment: const {
            'BASE_KEY': 'base',
            'AGY_CLI_MODEL_API_MAX_RETRIES': '2',
          },
          model: 'gemini-2.5-pro',
          maxContextTokens: 512000,
          launchEnv: const {
            'AGY_CLI_MODEL_API_MAX_RETRIES': '9',
            'CUSTOM_FLAG': 'enabled',
          },
        );
        expect(env['BASE_KEY'], 'base');
        expect(
          env['AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS'],
          defaults['AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS'],
        );
        expect(env['AGY_CLI_MODEL_API_MAX_RETRIES'], '9');
        expect(env['CUSTOM_FLAG'], 'enabled');
        expect(env['AGY_CLI_AUTO_COMPACT_OVERRIDE'], '512000');

        final explicitCompactEnv =
            AntigravityAcpTransport.buildProcessEnvironment(
              baseEnvironment: const {},
              model: 'gemini-2.5-pro',
              maxContextTokens: 512000,
              launchEnv: const {'AGY_CLI_AUTO_COMPACT_OVERRIDE': '300000'},
            );
        expect(explicitCompactEnv['AGY_CLI_AUTO_COMPACT_OVERRIDE'], '300000');

        final sanitizedEnv = AntigravityAcpTransport.buildProcessEnvironment(
          baseEnvironment: const {},
          model: 'gemini-2.5-pro',
          maxContextTokens: 256000,
          launchEnv: const {
            'AGY_CLI_MODEL_API_MAX_RETRIES': '-1',
            'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': 'abc',
          },
        );
        expect(
          sanitizedEnv.containsKey('AGY_CLI_MODEL_API_MAX_RETRIES'),
          isFalse,
        );
        expect(
          sanitizedEnv.containsKey('AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS'),
          isFalse,
        );

        final zeroEnv = AntigravityAcpTransport.buildProcessEnvironment(
          baseEnvironment: const {},
          model: 'gemini-2.5-pro',
          maxContextTokens: 256000,
          launchEnv: const {
            'AGY_CLI_MODEL_API_MAX_RETRIES': ' 0 ',
            'AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS': '15',
          },
        );
        expect(zeroEnv['AGY_CLI_MODEL_API_MAX_RETRIES'], '0');
        expect(zeroEnv['AGY_CLI_BACKGROUND_TASK_IDLE_NUDGE_SECONDS'], '15');
      },
    );

    test('convertAcpUsage maps camelCase ACP usage fields and skips zeros', () {
      expect(AntigravityAcpTransport.convertAcpUsage(null), isNull);
      expect(
        AntigravityAcpTransport.convertAcpUsage({
          'inputTokens': 0,
          'outputTokens': 0,
        }),
        isNull,
      );

      expect(
        AntigravityAcpTransport.convertAcpUsage({
          'inputTokens': 1200,
          'outputTokens': 340,
          'cachedReadTokens': 800,
          'cachedWriteTokens': 150,
          'thoughtTokens': 95,
          'totalTokens': 1540,
        }),
        {
          'input_tokens': 1200,
          'output_tokens': 340,
          'cache_creation_input_tokens': 150,
          'cache_read_input_tokens': 800,
          'output_tokens_details': {'thinking_tokens': 95},
        },
      );
    });

    test(
      'mapAcpTool maps read, edit diff, bash, glob, grep, ask_question, subagent, and mcp tools',
      () {
        final read = AntigravityAcpTransport.mapAcpTool('view_file', {
          'AbsolutePath': '/repo/a.dart',
          'StartLine': 10,
          'EndLine': 30,
        }, '');
        expect(read.name, 'Read');
        expect(read.input, {
          'file_path': '/repo/a.dart',
          'offset': 10,
          'limit': 21,
        });

        final edit = AntigravityAcpTransport.mapAcpTool(
          'edit_file',
          {
            'TargetFile': '/repo/b.dart',
            'Target': 'foo',
            'Replacement': 'bar',
          },
          'updated',
          diffContent: (
            path: '/repo/b.dart',
            oldText: 'alpha\nfoo\nomega',
            newText: 'alpha\nbar\nomega',
          ),
        );
        expect(edit.name, 'Edit');
        expect(edit.input['file_path'], '/repo/b.dart');
        expect(edit.input['old_string'], 'foo');
        expect(edit.input['new_string'], 'bar');
        expect(edit.structuredResult?['filePath'], '/repo/b.dart');
        expect(edit.structuredResult?['originalFile'], 'alpha\nfoo\nomega');
        expect(edit.structuredResult?['structuredPatch'], isA<List<Object?>>());

        final bash = AntigravityAcpTransport.mapAcpTool('run_command', {
          'CommandLine': 'flutter test --no-pub',
          'Description': 'Run unit tests',
        }, '');
        expect(bash.name, 'Bash');
        expect(bash.input['command'], 'flutter test --no-pub');
        expect(bash.input['description'], 'Run unit tests');

        final glob = AntigravityAcpTransport.mapAcpTool('find_by_name', {
          'Pattern': '*_test.dart',
          'SearchDirectory': '/repo',
        }, '');
        expect(glob.name, 'Glob');
        expect(glob.input, {'pattern': '*_test.dart', 'path': '/repo'});

        final grep = AntigravityAcpTransport.mapAcpTool('grep_search', {
          'Query': 'AntigravityAcpTransport',
          'SearchPath': '/repo/lib',
        }, '');
        expect(grep.name, 'Grep');
        expect(grep.input, {
          'pattern': 'AntigravityAcpTransport',
          'path': '/repo/lib',
        });

        final ask = AntigravityAcpTransport.mapAcpTool('ask_question', {
          'questions': [
            {
              'question': 'Pick targets',
              'header': 'Target',
              'is_multi_select': true,
              'options': ['macOS', 'Linux'],
            },
          ],
        }, '');
        expect(ask.name, 'AskUserQuestion');
        expect(ask.input, {
          'questions': [
            {
              'question': 'Pick targets',
              'header': 'Target',
              'multiSelect': true,
              'options': [
                {'label': 'macOS'},
                {'label': 'Linux'},
              ],
            },
          ],
        });

        final batchEdit = AntigravityAcpTransport.mapAcpTool('edit_file', {
          'Path': '/repo/batch.dart',
          'Edits': [
            {'TargetContent': 'a', 'ReplacementContent': 'b'},
            {'TargetContent': 'c', 'ReplacementContent': 'd'},
          ],
        }, '');
        expect(batchEdit.name, 'MultiEdit');
        expect(batchEdit.input, {
          'file_path': '/repo/batch.dart',
          'edits': [
            {'old_string': 'a', 'new_string': 'b'},
            {'old_string': 'c', 'new_string': 'd'},
          ],
        });
        expect(
          (batchEdit.structuredResult?['structuredPatch'] as List?)?.length,
          2,
        );

        final appendWrite = AntigravityAcpTransport.mapAcpTool('write_file', {
          'TargetFile': '/repo/log.txt',
          'Content': 'line 2\n',
          'Append': true,
        }, '');
        expect(appendWrite.name, 'Write');
        expect(appendWrite.input, {
          'file_path': '/repo/log.txt',
          'content': 'line 2\n',
          'append': true,
        });
        expect(appendWrite.structuredResult?['type'], 'update');
        expect(appendWrite.structuredResult?['structuredPatch'], isA<List>());

        final createWrite = AntigravityAcpTransport.mapAcpTool('write_file', {
          'TargetFile': '/repo/new.txt',
          'Content': 'hello',
        }, '');
        expect(createWrite.structuredResult?['type'], 'create');

        final overwriteWrite = AntigravityAcpTransport.mapAcpTool(
          'write_file',
          {
            'TargetFile': '/repo/existing.txt',
            'Content': 'after',
          },
          '',
          diffContent: (
            path: '/repo/existing.txt',
            oldText: 'before',
            newText: 'after',
          ),
        );
        expect(overwriteWrite.structuredResult?['type'], isNull);
        expect(overwriteWrite.structuredResult?['originalFile'], 'before');
        expect(overwriteWrite.structuredResult?['structuredPatch'], isA<List>());

        final workflow = AntigravityAcpTransport.mapAcpTool('run_workflow', {
          'Description': 'Verify ACP slice',
          'ScriptPath': '/repo/check.py',
          'Cwd': '/repo',
          'Args': {'strict': true},
        }, '');
        expect(workflow.name, 'Workflow');
        expect(workflow.input, {
          'name': 'Verify ACP slice',
          'script': '/repo/check.py',
          'cwd': '/repo',
          'args': {'strict': true},
        });

        final sendMsg = AntigravityAcpTransport.mapAcpTool('send_message', {
          'Recipient': 'worker-1',
          'Message': 'Status update',
        }, '');
        expect(sendMsg.name, 'SendMessage');
        expect(sendMsg.input['recipient'], 'worker-1');

        final swarm = AntigravityAcpTransport.mapAcpTool('swarm', {
          'action': 'add',
          'name': 'verifier',
        }, '');
        expect(swarm.name, 'Swarm');

        expect(
          AntigravityAcpTransport.mapAcpTool('post_message', {'text': 'hi'}, '').name,
          'PostMessage',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool('read_board', {'since': 1}, '').name,
          'ReadBoard',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool('swarm_wait', {'since': 1}, '').name,
          'SwarmWait',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool(
            'manage_subagents',
            {'action': 'list'},
            '',
          ).name,
          'ManageSubagents',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool(
            'define_subagent',
            {'name': 'auditor'},
            '',
          ).name,
          'DefineSubagent',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool(
            'schedule',
            {'DurationSeconds': 30, 'Prompt': 'check'},
            '',
          ).name,
          'Schedule',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool(
            'list_resources',
            {'ServerName': 'github'},
            '',
          ).name,
          'ListResources',
        );
        expect(
          AntigravityAcpTransport.mapAcpTool(
            'read_resource',
            {'ServerName': 'github', 'Uri': 'repo://readme'},
            '',
          ).name,
          'ReadResource',
        );

        final subagent = AntigravityAcpTransport.mapAcpTool('invoke_subagent', {
          'subagent_type': 'explorer',
          'description': 'Inspect files',
          'prompt': 'List files',
        }, '');
        expect(subagent.name, 'Agent');
        expect(subagent.input, {
          'subagent_type': 'explorer',
          'description': 'Inspect files',
          'prompt': 'List files',
        });

        final mcp = AntigravityAcpTransport.mapAcpTool('mcp__ayte__custom', {
          'foo': 'bar',
        }, '');
        expect(mcp.name, 'mcp__ayte__custom');
        expect(mcp.input, {'foo': 'bar'});
      },
    );
  });

  group('AntigravityAcpTransport stdio protocol', () {
    late Directory tmpDir;
    late Directory cwdDir;
    late Directory homeDir;
    late FakeCliExecutable fakeAcp;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('agy_acp_test_');
      cwdDir = Directory(p.join(tmpDir.path, 'workspace'))..createSync();
      homeDir = Directory(p.join(tmpDir.path, 'home'))..createSync();
      fakeAcp = _createFakeAcpServer(tmpDir);
    });

    tearDown(() async {
      await AntigravityAcpTransport.stopAll();
      await fakeAcp.terminateProcesses();
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test(
      'handshake runs initialize + session/new, propagates commands, title, usage, and context usage',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'handshake_and_updates',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            model: 'gemini-3-pro',
            permissionMode: 'default',
            readable: [tmpDir.path],
            persist: false,
          ),
          sandbox: true,
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.write({
          'type': 'control_request',
          'request_id': 'ctrl-init-1',
          'request': {'subtype': 'initialize'},
        });

        final initResp = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'ctrl-init-1',
        );
        final initBody = (initResp['response'] as Map).cast<String, Object?>();
        expect(initBody['subtype'], 'success');
        final initPayload = (initBody['response'] as Map)
            .cast<String, Object?>();
        expect(
          (initPayload['account'] as Map?)?['subscriptionType'],
          'Antigravity Ultra',
        );
        final cmds = initPayload['commands'] as List<Object?>;
        expect(
          cmds.any((c) => c is Map && c['name'] == 'acp-check'),
          isTrue,
        );

        final sysInit = await _waitForMessage(
          received,
          (m) => m['type'] == 'system' && m['subtype'] == 'init',
        );
        expect(sysInit['session_id'], 'acp-sess-new-1');
        expect(sysInit['permissionMode'], 'default');

        final titleChanged = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'system' && m['subtype'] == 'session_title_changed',
        );
        expect(titleChanged['title'], 'ACP Session Title');

        transport.write({
          'type': 'control_request',
          'request_id': 'ctrl-ctx-1',
          'request': {'subtype': 'get_context_usage'},
        });
        final ctxResp = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'ctrl-ctx-1',
        );
        final ctxPayload = ((ctxResp['response'] as Map)['response'] as Map)
            .cast<String, Object?>();
        expect(ctxPayload['totalTokens'], 12345);
        expect(ctxPayload['maxTokens'], greaterThan(0));

        final events = _readCapturedEvents(fakeAcp.capturePath);
        final argEvent = events.firstWhere((e) => e['event'] == 'spawn');
        final spawnedArgs = (argEvent['args'] as List).cast<String>();
        expect(spawnedArgs.take(3), ['acp', '--stdio', '--sandbox']);
        expect(spawnedArgs, contains('--add-dir'));

        final rpcMethods = events
            .where((e) => e['event'] == 'rpc')
            .map((e) => e['method'])
            .toList();
        expect(rpcMethods, containsAllInOrder(['initialize', 'session/new']));

        final initRpc = events.firstWhere(
          (e) => e['event'] == 'rpc' && e['method'] == 'initialize',
        );
        final initParams = initRpc['params'] as Map;
        expect(initParams['protocolVersion'], 1);
        expect((initParams['clientInfo'] as Map)['name'], 'ayte');

        final newRpc = events.firstWhere(
          (e) => e['event'] == 'rpc' && e['method'] == 'session/new',
        );
        final newParams = newRpc['params'] as Map;
        expect(newParams['cwd'], cwdDir.path);
        expect(newParams['mcpServers'], isA<List<Object?>>());
        expect((newParams['_meta'] as Map)['antigravity'], isA<Map>());
      },
    );

    test(
      'resume calls session/load and suppresses replayed chunks while keeping usage_update',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'resume_replay',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            resume: 'resume-acp-42',
            persist: false,
          ),
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.write({
          'type': 'control_request',
          'request_id': 'ctrl-load-1',
          'request': {'subtype': 'initialize'},
        });

        final initResp = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'ctrl-load-1',
        );
        expect((initResp['response'] as Map)['subtype'], 'success');

        final sysInit = await _waitForMessage(
          received,
          (m) => m['type'] == 'system' && m['subtype'] == 'init',
        );
        expect(sysInit['session_id'], 'resume-acp-42');

        // Replayed agent text and tool calls during session/load must be suppressed.
        expect(
          received.where(
            (m) =>
                m['type'] == 'stream_event' ||
                m['type'] == 'assistant' ||
                m['type'] == 'user',
          ),
          isEmpty,
        );

        transport.write({
          'type': 'control_request',
          'request_id': 'ctrl-ctx-load',
          'request': {'subtype': 'get_context_usage'},
        });
        final ctxResp = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'ctrl-ctx-load',
        );
        final ctxPayload = ((ctxResp['response'] as Map)['response'] as Map)
            .cast<String, Object?>();
        expect(ctxPayload['totalTokens'], 54321);

        final events = _readCapturedEvents(fakeAcp.capturePath);
        final methods = events
            .where((e) => e['event'] == 'rpc')
            .map((e) => e['method'])
            .toList();
        expect(methods, contains('session/load'));
        expect(methods, isNot(contains('session/new')));
        final loadRpc = events.firstWhere(
          (e) => e['event'] == 'rpc' && e['method'] == 'session/load',
        );
        expect((loadRpc['params'] as Map)['sessionId'], 'resume-acp-42');
      },
    );

    test(
      'sendUserText and sendUserContent stream thoughts, multi-step tools, subagent updates, images, and final result',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'streaming_prompt_and_tools',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            permissionMode: 'bypassPermissions',
            persist: false,
          ),
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.sendUserText('Inspect workspace files');

        final resultMsg = await _waitForMessage(
          received,
          (m) => m['type'] == 'result',
        );
        expect(resultMsg['subtype'], 'success');
        expect(resultMsg['is_error'], isFalse);
        final hasFinalText = received.any((m) {
          if (m['type'] != 'assistant') return false;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'];
          if (content is! List) return false;
          return content.any(
            (b) => b is Map && b['type'] == 'text' && b['text'] == 'Done inspecting.',
          );
        });
        expect(hasFinalText, isTrue);
        expect(
          (resultMsg['usage'] as Map?)?['input_tokens'],
          equals(2100),
        );
        expect(
          (resultMsg['usage'] as Map?)?['output_tokens'],
          equals(320),
        );

        // Verify streamed thought delta, tool_use blocks, tool_results, and final text.
        final hasThinking = received.any((m) {
          if (m['type'] != 'stream_event') return false;
          final ev = (m['event'] as Map?)?.cast<String, Object?>();
          final delta = (ev?['delta'] as Map?)?.cast<String, Object?>();
          return delta?['type'] == 'thinking_delta' &&
              delta?['thinking'] == 'Thinking...';
        });
        expect(hasThinking, isTrue);

        final toolUseNames = <String>[];
        for (final m in received) {
          if (m['type'] != 'assistant') continue;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'];
          if (content is! List) continue;
          for (final block in content) {
            if (block is Map && block['type'] == 'tool_use') {
              toolUseNames.add('${block['name']}');
            }
          }
        }
        expect(toolUseNames, containsAll(['Read', 'Agent']));

        final toolResultCount = received.where((m) {
          if (m['type'] != 'user') return false;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'];
          if (content is! List) return false;
          return content.any((b) => b is Map && b['type'] == 'tool_result');
        }).length;
        expect(toolResultCount, 2);

        // Ensure final result came AFTER the subagent/background update.
        final subagentToolIdx = received.indexWhere((m) {
          if (m['type'] != 'user') return false;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'] as List?;
          return content?.any(
                (b) => b is Map && b['tool_use_id'] == 'call-subagent-2',
              ) ??
              false;
        });
        final resultIdx = received.indexWhere((m) => m['type'] == 'result');
        expect(subagentToolIdx, greaterThanOrEqualTo(0));
        expect(resultIdx, greaterThan(subagentToolIdx));

        // Second turn: sendUserContent with image block -> native ACP image block.
        received.clear();
        transport.sendUserContent([
          const {'type': 'text', 'text': 'Check screenshot'},
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': 'image/png',
              'data': base64Encode([1, 2, 3, 4]),
            },
          },
        ]);
        await _waitForMessage(received, (m) => m['type'] == 'result');

        final events = _readCapturedEvents(fakeAcp.capturePath);
        final promptRpcs = events
            .where((e) => e['event'] == 'rpc' && e['method'] == 'session/prompt')
            .toList();
        expect(promptRpcs, hasLength(2));
        final secondPromptBlocks =
            (promptRpcs[1]['params'] as Map)['prompt'] as List<Object?>;
        expect(secondPromptBlocks, [
          {'type': 'text', 'text': 'Check screenshot'},
          {
            'type': 'image',
            'mimeType': 'image/png',
            'data': base64Encode([1, 2, 3, 4]),
          },
        ]);
      },
    );

    test(
      'session/request_permission handles string rpc ids for allow and deny via sendControlResponse',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'permission_allow_then_deny',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            permissionMode: 'default',
            persist: false,
          ),
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.sendUserText('Run commands with approval');

        final allowReq = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_request' &&
              (m['request'] as Map?)?['tool_use_id'] == 'perm-call-1',
        );
        final allowReqBody = (allowReq['request'] as Map)
            .cast<String, Object?>();
        expect(allowReqBody['subtype'], 'can_use_tool');
        expect(allowReqBody['tool_name'], 'Bash');
        expect(
          (allowReqBody['input'] as Map?)?['command'],
          'echo allow-me',
        );

        transport.sendControlResponse(
          allowReq['request_id'] as String,
          {
            'behavior': 'allow',
            'updatedInput': allowReqBody['input'],
          },
        );

        final denyReq = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_request' &&
              (m['request'] as Map?)?['tool_use_id'] == 'perm-call-2',
        );
        final denyReqBody = (denyReq['request'] as Map).cast<String, Object?>();
        expect(denyReqBody['tool_name'], 'Bash');
        expect(
          (denyReqBody['input'] as Map?)?['command'],
          'rm -rf /tmp/something',
        );

        transport.sendControlResponse(
          denyReq['request_id'] as String,
          {'behavior': 'deny', 'message': 'Blocked by user'},
        );

        final permDeniedEvent = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'system' &&
              m['subtype'] == 'permission_denied' &&
              m['tool_use_id'] == 'perm-call-2',
        );
        expect(permDeniedEvent['tool_use_id'], 'perm-call-2');

        final resultMsg = await _waitForMessage(
          received,
          (m) => m['type'] == 'result',
        );
        expect(resultMsg['subtype'], 'success');

        final events = _readCapturedEvents(fakeAcp.capturePath);
        final permReplies = events
            .where((e) => e['event'] == 'client_rpc_result')
            .toList();
        expect(permReplies, hasLength(2));
        expect(permReplies[0]['id'], 'perm-str-1');
        expect(permReplies[0]['id'], isA<String>());
        expect(permReplies[0]['result'], {
          'outcome': {'outcome': 'selected', 'optionId': 'allow_once'},
        });
        expect(permReplies[1]['id'], 'perm-str-2');
        expect(permReplies[1]['result'], {
          'outcome': {'outcome': 'selected', 'optionId': 'reject_once'},
        });
      },
    );

    test(
      'ask_question emits AskUserQuestion control_request, suppresses CLI menu fallback, and forwards answer via follow-up prompt',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'ask_question_flow',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            permissionMode: 'default',
            persist: false,
          ),
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.sendUserText('Ask me something');

        final askReq = await _waitForMessage(
          received,
          (m) =>
              m['type'] == 'control_request' &&
              (m['request'] as Map?)?['tool_name'] == 'AskUserQuestion',
        );
        final askReqBody = (askReq['request'] as Map).cast<String, Object?>();
        final questions = (askReqBody['input'] as Map)['questions'] as List;
        expect(questions.first, {
          'question': 'Choose framework',
          'header': 'Framework',
          'multiSelect': true,
          'options': [
            {'label': 'Flutter'},
            {'label': 'Dart'},
          ],
        });

        // Give any incoming fallback menu text a moment if it hadn't arrived yet;
        // verify fallback text is suppressed while question is pending.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          received.any((m) {
            if (m['type'] != 'stream_event') return false;
            final delta = (m['event'] as Map?)?['delta'] as Map?;
            return '${delta?['text'] ?? ''}'.contains('Pick one:');
          }),
          isFalse,
        );

        transport.sendControlResponse(askReq['request_id'] as String, {
          'behavior': 'allow',
          'updatedInput': {
            ...askReqBody['input'] as Map,
            'answers': {'Choose framework': 'Flutter'},
          },
        });

        final resultMsg = await _waitForMessage(
          received,
          (m) => m['type'] == 'result',
        );
        expect(resultMsg['subtype'], 'success');
        expect(resultMsg['is_error'], isFalse);
        final confirmedText = received.any((m) {
          if (m['type'] != 'assistant') return false;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'];
          if (content is! List) return false;
          return content.any(
            (b) =>
                b is Map && b['type'] == 'text' && b['text'] == 'Confirmed Flutter.',
          );
        });
        expect(confirmedText, isTrue);

        final events = _readCapturedEvents(fakeAcp.capturePath);
        final promptRpcs = events
            .where((e) => e['event'] == 'rpc' && e['method'] == 'session/prompt')
            .toList();
        expect(promptRpcs, hasLength(2));
        expect((promptRpcs[1]['params'] as Map)['prompt'], [
          {'type': 'text', 'text': 'Flutter'},
        ]);
      },
    );

    test('interrupt sends session/cancel notification and settles active turn cleanly', () async {
      final transport = AntigravityAcpTransport.forTesting(
        executable: fakeAcp.executablePath,
        environment: {
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          'FAKE_ACP_SCENARIO': 'hang_until_cancel',
        },
        launch: ClaudeLaunch(
          cwd: cwdDir.path,
          permissionMode: 'default',
          persist: false,
        ),
      );

      final received = <Map<String, Object?>>[];
      final sub = transport.messages.listen(received.add);
      addTearDown(() async {
        await sub.cancel();
        transport.close();
      });

      transport.sendUserText('Long task');
      await _waitForMessage(
        received,
        (m) => m['type'] == 'stream_event',
      );

      await transport.interrupt();

      final resultMsg = await _waitForMessage(
        received,
        (m) => m['type'] == 'result',
      );
      expect(resultMsg['subtype'], 'error_during_execution');
      expect(resultMsg['is_error'], isFalse);

      final events = _readCapturedEvents(fakeAcp.capturePath);
      final cancelNotif = events.firstWhere(
        (e) => e['event'] == 'notification' && e['method'] == 'session/cancel',
      );
      expect((cancelNotif['params'] as Map)['sessionId'], 'acp-sess-new-1');
    });

    test('errors: missing cwd throws ClaudeFolderGone, handshake exit surfaces stderr, close shuts down process', () async {
      final missingPath = p.join(tmpDir.path, 'missing_cwd');
      await expectLater(
        startAntigravityAcpSession(ClaudeLaunch(cwd: missingPath)),
        throwsA(isA<ClaudeFolderGone>()),
      );

      // 1. Handshake non-zero exit surfaces stderr diagnostics.
      final crashInit = AntigravityAcpTransport.forTesting(
        executable: fakeAcp.executablePath,
        environment: {
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          'FAKE_ACP_SCENARIO': 'crash_on_initialize',
        },
        launch: ClaudeLaunch(cwd: cwdDir.path, persist: false),
      );
      final crashMsgs = <Map<String, Object?>>[];
      final crashSub = crashInit.messages.listen(crashMsgs.add);
      addTearDown(() async {
        await crashSub.cancel();
        crashInit.close();
      });

      crashInit.write({
        'type': 'control_request',
        'request_id': 'ctrl-fail-init',
        'request': {'subtype': 'initialize'},
      });

      final initErrResp = await _waitForMessage(
        crashMsgs,
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map?)?['request_id'] == 'ctrl-fail-init',
      );
      final errBody = (initErrResp['response'] as Map).cast<String, Object?>();
      expect(errBody['subtype'], 'error');
      expect('${errBody['error']}', contains('auth token missing'));

      final exitMsg = await _waitForMessage(
        crashMsgs,
        (m) => m['type'] == 'transport_exit',
      );
      expect(exitMsg['code'], 42);
      expect('${exitMsg['stderr']}', contains('auth token missing'));
      await crashInit.exited;

      // 2. JSON-RPC error during session/load surfaces in initialize control_response.
      final badResume = AntigravityAcpTransport.forTesting(
        executable: fakeAcp.executablePath,
        environment: {
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          'FAKE_ACP_SCENARIO': 'fail_session_load',
        },
        launch: ClaudeLaunch(
          cwd: cwdDir.path,
          resume: 'no-such-session',
          persist: false,
        ),
      );
      final badResumeMsgs = <Map<String, Object?>>[];
      final badResumeSub = badResume.messages.listen(badResumeMsgs.add);
      addTearDown(() async {
        await badResumeSub.cancel();
        badResume.close();
      });

      badResume.write({
        'type': 'control_request',
        'request_id': 'ctrl-fail-load',
        'request': {'subtype': 'initialize'},
      });
      final loadErrResp = await _waitForMessage(
        badResumeMsgs,
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map?)?['request_id'] == 'ctrl-fail-load',
      );
      final loadErrBody = (loadErrResp['response'] as Map)
          .cast<String, Object?>();
      expect(loadErrBody['subtype'], 'error');
      expect('${loadErrBody['error']}', contains('session not found'));
      badResume.close();
      await badResume.exited;

      // 3. Process crashing mid-prompt emits error result + ClaudeExit; close() cleans up live process.
      final midCrash = AntigravityAcpTransport.forTesting(
        executable: fakeAcp.executablePath,
        environment: {
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          'FAKE_ACP_SCENARIO': 'crash_mid_prompt',
        },
        launch: ClaudeLaunch(cwd: cwdDir.path, persist: false),
      );
      final midMsgs = <Map<String, Object?>>[];
      final midSub = midCrash.messages.listen(midMsgs.add);
      addTearDown(() async {
        await midSub.cancel();
        midCrash.close();
      });

      midCrash.sendUserText('Trigger mid-turn crash');
      final midResult = await _waitForMessage(
        midMsgs,
        (m) => m['type'] == 'result',
      );
      expect(midResult['is_error'], isTrue);
      expect('${midResult['result']}', contains('unexpected worker crash'));
      final midExit = await _waitForMessage(
        midMsgs,
        (m) => m['type'] == 'transport_exit',
      );
      expect(midExit['code'], 9);
      await midCrash.exited;
    });

    test('close gracefully terminates running ACP process and completes exited', () async {
      final transport = AntigravityAcpTransport.forTesting(
        executable: fakeAcp.executablePath,
        environment: {
          'HOME': homeDir.path,
          'USERPROFILE': homeDir.path,
          'FAKE_ACP_SCENARIO': 'handshake_and_updates',
        },
        launch: ClaudeLaunch(cwd: cwdDir.path, persist: false),
      );

      final received = <Map<String, Object?>>[];
      final sub = transport.messages.listen(received.add);
      addTearDown(sub.cancel);

      transport.write({
        'type': 'control_request',
        'request_id': 'ctrl-close-init',
        'request': {'subtype': 'initialize'},
      });
      await _waitForMessage(
        received,
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map?)?['request_id'] == 'ctrl-close-init',
      );

      transport.close();
      await transport.exited.timeout(const Duration(seconds: 5));
    });

    test(
      'terminal tool_call_update without rawInput retains stored raw params and settles run_workflow notifications',
      () async {
        final transport = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'terminal_update_without_raw_input',
          },
          launch: ClaudeLaunch(
            cwd: cwdDir.path,
            permissionMode: 'bypassPermissions',
            persist: false,
          ),
        );

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          transport.close();
        });

        transport.sendUserText('Run multi edit and workflow');

        final resultMsg = await _waitForMessage(
          received,
          (m) => m['type'] == 'result',
        );
        expect(resultMsg['subtype'], 'success');

        final editResultMsg = received.firstWhere((m) {
          if (m['type'] != 'user') return false;
          final msg = (m['message'] as Map?)?.cast<String, Object?>();
          final content = msg?['content'] as List?;
          return content?.any(
                (b) => b is Map && b['tool_use_id'] == 'call-edit-raw',
              ) ??
              false;
        });
        final editToolUseResult =
            (editResultMsg['tool_use_result'] as Map?)?.cast<String, Object?>();
        expect(editToolUseResult, isNotNull);
        expect(editToolUseResult?['filePath'], '/repo/keep.dart');
        expect(
          (editToolUseResult?['structuredPatch'] as List?)?.length,
          2,
        );

        final wfStart = received.firstWhere(
          (m) => m['type'] == 'system' && m['subtype'] == 'task_started',
        );
        expect(wfStart['tool_use_id'], 'call-wf-1');
        expect(wfStart['task_type'], 'local_workflow');
        expect(wfStart['description'], 'Audit slices');

        final wfDone = received.firstWhere(
          (m) => m['type'] == 'system' && m['subtype'] == 'task_notification',
        );
        expect(wfDone['tool_use_id'], 'call-wf-1');
        expect(wfDone['status'], 'completed');
        expect(wfDone['summary'], 'Workflow OK');
      },
    );

    test(
      'registers peer runtime with AntigravityTransport for composite count, stopAll, and account-switch respawn',
      () async {
        var peerActive = 2;
        var peerStopped = false;
        var peerSwitched = false;
        AntigravityTransport.registerPeerRuntime(
          id: 'test-peer',
          activeCount: () => peerActive,
          stopAll: () async {
            peerStopped = true;
            peerActive = 0;
          },
          onAccountSwitched: () {
            peerSwitched = true;
          },
        );
        addTearDown(() {
          AntigravityTransport.unregisterPeerRuntimeForTesting('test-peer');
        });

        final t1 = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'handshake_and_updates',
          },
          launch: ClaudeLaunch(cwd: cwdDir.path, persist: false),
        );
        final msgs1 = <Map<String, Object?>>[];
        final sub1 = t1.messages.listen(msgs1.add);
        addTearDown(() async {
          await sub1.cancel();
          t1.close();
        });

        t1.write({
          'type': 'control_request',
          'request_id': 'peer-init-1',
          'request': {'subtype': 'initialize'},
        });
        await _waitForMessage(
          msgs1,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'peer-init-1',
        );

        expect(
          KernelRuntime.instance.activeCount(antigravityBuiltinProviderId),
          3,
        );

        const dummyAccount = AntigravityAccount(
          id: 'acc-1',
          email: 'user@example.com',
          token: AntigravityTokenData(
            accessToken: 'tok',
            refreshToken: 'ref',
            expiresIn: 3600,
            expiryTimestamp: 0,
          ),
          createdAt: 0,
          lastUsed: 0,
        );
        await AntigravityAccounts.onActiveAccountSwitched!(dummyAccount);
        expect(peerSwitched, isTrue);
        expect(
          KernelRuntime.instance.activeCount(antigravityBuiltinProviderId),
          2,
        );

        final t2 = AntigravityAcpTransport.forTesting(
          executable: fakeAcp.executablePath,
          environment: {
            'HOME': homeDir.path,
            'USERPROFILE': homeDir.path,
            'FAKE_ACP_SCENARIO': 'handshake_and_updates',
          },
          launch: ClaudeLaunch(cwd: cwdDir.path, persist: false),
        );
        final msgs2 = <Map<String, Object?>>[];
        final sub2 = t2.messages.listen(msgs2.add);
        addTearDown(() async {
          await sub2.cancel();
          t2.close();
        });

        t2.write({
          'type': 'control_request',
          'request_id': 'peer-init-2',
          'request': {'subtype': 'initialize'},
        });
        await _waitForMessage(
          msgs2,
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'peer-init-2',
        );
        expect(
          KernelRuntime.instance.activeCount(antigravityBuiltinProviderId),
          3,
        );

        await KernelRuntime.instance.stopKernel(antigravityBuiltinProviderId);
        expect(peerStopped, isTrue);
        expect(
          KernelRuntime.instance.activeCount(antigravityBuiltinProviderId),
          0,
        );
        await t2.exited.timeout(const Duration(seconds: 5));
      },
    );
  });
}

Future<Map<String, Object?>> _waitForMessage(
  List<Map<String, Object?>> received,
  bool Function(Map<String, Object?>) predicate, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    for (final msg in [...received]) {
      if (predicate(msg)) return msg;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw TimeoutException(
    'Timed out waiting for message after ${timeout.inSeconds}s. Received (${received.length}): $received',
  );
}

List<Map<String, Object?>> _readCapturedEvents(String path) {
  final file = File(path);
  if (!file.existsSync()) return const [];
  return [
    for (final line in file.readAsLinesSync())
      if (line.trim().isNotEmpty)
        (jsonDecode(line) as Map).cast<String, Object?>(),
  ];
}

FakeCliExecutable _createFakeAcpServer(Directory tmpDir) {
  return FakeCliExecutable.create(
    tmpDir,
    name: 'agy',
    dartBody: r'''
Future<void> main(List<String> args) async {
  final scenario = Platform.environment['FAKE_ACP_SCENARIO'] ?? 'handshake_and_updates';
  recordEvent({'event': 'spawn', 'args': args, 'scenario': scenario});

  var activeSessionId = 'acp-sess-new-1';
  Object? pendingPromptId;
  Object? askFirstPromptId;
  bool waitingForCancel = false;
  int promptCount = 0;
  final pendingClientRpcs = <Object?, Completer<Map<String, Object?>>>{};

  void sendJson(Map<String, Object?> payload) {
    stdout.writeln(jsonEncode(payload));
  }

  void sendResult(Object? id, Map<String, Object?> result) {
    sendJson({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void sendError(Object? id, int code, String message) {
    sendJson({
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': message},
    });
  }

  void sendSessionUpdate(Map<String, Object?> update) {
    sendJson({
      'jsonrpc': '2.0',
      'method': 'session/update',
      'params': {'sessionId': activeSessionId, 'update': update},
    });
  }

  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    final msg = (jsonDecode(line) as Map).cast<String, Object?>();
    final hasMethod = msg.containsKey('method');
    final hasId = msg.containsKey('id');

    if (!hasMethod && hasId) {
      recordEvent({
        'event': 'client_rpc_result',
        'id': msg['id'],
        'result': msg['result'],
        'error': msg['error'],
      });
      final completer = pendingClientRpcs.remove(msg['id']);
      if (completer != null && !completer.isCompleted) {
        completer.complete(msg);
      }
      continue;
    }

    final method = msg['method'] as String? ?? '';
    final params = (msg['params'] as Map?)?.cast<String, Object?>() ?? const {};
    if (hasId) {
      recordEvent({
        'event': 'rpc',
        'id': msg['id'],
        'method': method,
        'params': params,
      });
    } else {
      recordEvent({
        'event': 'notification',
        'method': method,
        'params': params,
      });
    }

    if (method == 'initialize') {
      if (scenario == 'crash_on_initialize') {
        stderr.writeln('auth token missing or expired');
        await stderr.flush();
        exit(42);
      }
      sendResult(msg['id'], {
        'protocolVersion': 1,
        'agentInfo': {'name': 'antigravity', 'version': '1.5.25'},
        'agentCapabilities': {
          'loadSession': true,
          'promptCapabilities': {'image': true},
          '_meta': {
            'antigravity': {
              'systemPrompt': {'append': true},
            },
          },
        },
      });
      continue;
    }

    if (method == 'session/new') {
      sendSessionUpdate({
        'sessionUpdate': 'available_commands_update',
        'availableCommands': [
          {'name': 'acp-check', 'description': 'Run ACP check'},
        ],
      });
      sendSessionUpdate({
        'sessionUpdate': 'usage_update',
        'used': 12345,
        'size': 1048576,
      });
      sendSessionUpdate({
        'sessionUpdate': 'session_info_update',
        'title': 'ACP Session Title',
      });
      sendResult(msg['id'], {
        'sessionId': activeSessionId,
        'models': {
          'currentModelId': 'gemini-3-pro-high',
          'availableModels': [
            {'modelId': 'gemini-3-pro-low', 'name': 'Gemini 3 Pro Low'},
            {'modelId': 'gemini-3-pro-high', 'name': 'Gemini 3 Pro High'},
          ],
        },
        'modes': {'currentModeId': 'default'},
        'configOptions': [
          {'id': 'model', 'currentValue': 'gemini-3-pro-high'},
        ],
        '_meta': {
          'antigravity': {
            'tier': {'name': 'Antigravity Ultra'},
          },
        },
      });
      continue;
    }

    if (method == 'session/load') {
      if (scenario == 'fail_session_load') {
        sendError(msg['id'], -32004, 'session not found');
        continue;
      }
      activeSessionId = params['sessionId'] as String? ?? 'resume-acp-42';
      sendSessionUpdate({
        'sessionUpdate': 'user_message_chunk',
        'content': {'type': 'text', 'text': 'old user prompt'},
      });
      sendSessionUpdate({
        'sessionUpdate': 'tool_call',
        'toolCallId': 'replay-tool-1',
        'title': 'Read stale.dart',
        'status': 'completed',
        '_meta': {
          'antigravity': {'toolName': 'view_file'},
        },
        'rawInput': {'AbsolutePath': '/repo/stale.dart'},
      });
      sendSessionUpdate({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': 'old assistant reply'},
      });
      sendSessionUpdate({
        'sessionUpdate': 'usage_update',
        'used': 54321,
        'size': 1048576,
      });
      sendResult(msg['id'], {
        'sessionId': activeSessionId,
        'models': {'currentModelId': 'gemini-3-pro-high', 'availableModels': []},
        'modes': {'currentModeId': 'default'},
      });
      continue;
    }

    if (method == 'session/set_model' ||
        method == 'session/set_mode' ||
        method == 'session/set_config_option' ||
        method == 'session/close') {
      sendResult(msg['id'], {});
      continue;
    }

    if (method == 'session/cancel') {
      if (waitingForCancel && pendingPromptId != null) {
        final pid = pendingPromptId;
        pendingPromptId = null;
        waitingForCancel = false;
        sendResult(pid, {'stopReason': 'cancelled'});
      }
      continue;
    }

    if (method == 'session/prompt') {
      promptCount++;
      final rpcId = msg['id'];

      if (scenario == 'crash_mid_prompt') {
        sendSessionUpdate({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'Starting...'},
        });
        stderr.writeln('unexpected worker crash');
        await stderr.flush();
        exit(9);
      }

      if (scenario == 'hang_until_cancel') {
        pendingPromptId = rpcId;
        waitingForCancel = true;
        sendSessionUpdate({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'Working slowly...'},
        });
        continue;
      }

      if (scenario == 'terminal_update_without_raw_input') {
        sendSessionUpdate({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call-edit-raw',
          'title': 'Edit keep.dart',
          'status': 'in_progress',
          '_meta': {
            'antigravity': {'toolName': 'edit_file'},
          },
          'rawInput': {
            'Path': '/repo/keep.dart',
            'Edits': [
              {'TargetContent': 'old1', 'ReplacementContent': 'new1'},
              {'TargetContent': 'old2', 'ReplacementContent': 'new2'},
            ],
          },
        });
        sendSessionUpdate({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-edit-raw',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': 'Updated /repo/keep.dart'},
            },
          ],
        });
        sendSessionUpdate({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call-wf-1',
          'title': 'Run workflow',
          'status': 'in_progress',
          '_meta': {
            'antigravity': {'toolName': 'run_workflow'},
          },
          'rawInput': {
            'Description': 'Audit slices',
            'ScriptPath': '/tmp/wf.py',
          },
        });
        sendSessionUpdate({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-wf-1',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': 'Workflow OK'},
            },
          ],
        });
        sendSessionUpdate({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'Done.'},
        });
        sendResult(rpcId, {'stopReason': 'end_turn'});
        continue;
      }

      if (scenario == 'ask_question_flow') {
        if (promptCount == 1) {
          askFirstPromptId = rpcId;
          sendSessionUpdate({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-ask-1',
            'title': 'Ask user',
            'status': 'pending',
            '_meta': {
              'antigravity': {'toolName': 'ask_question'},
            },
            'rawInput': {
              'questions': [
                {
                  'question': 'Choose framework',
                  'header': 'Framework',
                  'is_multi_select': true,
                  'options': ['Flutter', 'Dart'],
                },
              ],
            },
          });
          sendSessionUpdate({
            'sessionUpdate': 'agent_message_chunk',
            'content': {
              'type': 'text',
              'text': 'Pick one:\n- [1] Flutter\n- [2] Dart',
            },
          });
        } else {
          sendSessionUpdate({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-ask-1',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': 'User selected Flutter'},
              },
            ],
          });
          sendSessionUpdate({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Confirmed Flutter.'},
          });
          sendResult(rpcId, {'stopReason': 'end_turn'});
          if (askFirstPromptId != null) {
            sendResult(askFirstPromptId, {'stopReason': 'end_turn'});
            askFirstPromptId = null;
          }
        }
        continue;
      }

      if (scenario == 'permission_allow_then_deny') {
        unawaited(() async {
          final c1 = Completer<Map<String, Object?>>();
          pendingClientRpcs['perm-str-1'] = c1;
          sendJson({
            'jsonrpc': '2.0',
            'id': 'perm-str-1',
            'method': 'session/request_permission',
            'params': {
              'sessionId': activeSessionId,
              'toolCall': {
                'toolCallId': 'perm-call-1',
                'title': 'echo allow-me',
                '_meta': {
                  'antigravity': {'toolName': 'run_command'},
                },
                'rawInput': {
                  'CommandLine': 'echo allow-me',
                  'Description': 'Allow test',
                },
              },
              'options': [
                {'optionId': 'allow_once', 'name': 'Allow once', 'kind': 'allow_once'},
                {'optionId': 'reject_once', 'name': 'Deny', 'kind': 'reject_once'},
              ],
            },
          });
          await c1.future;

          final c2 = Completer<Map<String, Object?>>();
          pendingClientRpcs['perm-str-2'] = c2;
          sendJson({
            'jsonrpc': '2.0',
            'id': 'perm-str-2',
            'method': 'session/request_permission',
            'params': {
              'sessionId': activeSessionId,
              'toolCall': {
                'toolCallId': 'perm-call-2',
                'title': 'rm -rf /tmp/something',
                '_meta': {
                  'antigravity': {'toolName': 'run_command'},
                },
                'rawInput': {
                  'CommandLine': 'rm -rf /tmp/something',
                },
              },
              'options': [
                {'optionId': 'allow_once', 'name': 'Allow once', 'kind': 'allow_once'},
                {'optionId': 'reject_once', 'name': 'Deny', 'kind': 'reject_once'},
              ],
            },
          });
          await c2.future;

          sendSessionUpdate({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Permissions processed.'},
          });
          sendResult(rpcId, {'stopReason': 'end_turn'});
        }());
        continue;
      }

      if (scenario == 'streaming_prompt_and_tools') {
        if (promptCount == 1) {
          sendSessionUpdate({
            'sessionUpdate': 'agent_thought_chunk',
            'content': {'type': 'text', 'text': 'Thinking...'},
          });
          sendSessionUpdate({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-read-1',
            'title': 'Read lib/main.dart',
            'status': 'in_progress',
            '_meta': {
              'antigravity': {'toolName': 'view_file'},
            },
            'rawInput': {'AbsolutePath': '/repo/lib/main.dart'},
          });
          sendSessionUpdate({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-read-1',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': 'void main() {}'},
              },
            ],
          });
          sendSessionUpdate({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-subagent-2',
            'title': 'Run subagent',
            'status': 'in_progress',
            '_meta': {
              'antigravity': {'toolName': 'invoke_subagent'},
            },
            'rawInput': {
              'subagent_type': 'explorer',
              'description': 'Scan code',
              'prompt': 'Scan',
            },
          });
          sendSessionUpdate({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-subagent-2',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': 'Subagent done'},
              },
            ],
          });
          sendSessionUpdate({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Done inspecting.'},
          });
          sendSessionUpdate({
            'sessionUpdate': 'usage_update',
            'used': 9800,
            'size': 1048576,
          });
          sendResult(rpcId, {
            'stopReason': 'end_turn',
            'usage': {
              'inputTokens': 2100,
              'outputTokens': 320,
              'cachedReadTokens': 400,
            },
          });
        } else {
          sendSessionUpdate({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Image noted.'},
          });
          sendResult(rpcId, {'stopReason': 'end_turn'});
        }
        continue;
      }

      sendResult(rpcId, {'stopReason': 'end_turn'});
    }
  }
}
''',
  );
}
