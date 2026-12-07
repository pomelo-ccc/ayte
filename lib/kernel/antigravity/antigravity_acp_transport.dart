import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:bao_agent/bao_agent.dart' show AgentPaths, agentVersion;
import 'package:bao_remote/local.dart'
    show ideIndexExcludedDirectories, walkUnignored;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../customize/customization_store.dart';
import '../../customize/customizations.dart';
import '../../customize/mcp_probe.dart';
import '../../customize/mcp_probe_io.dart' show probeMcpServer;
import '../../ide/ide_fuzzy.dart' show ideFuzzyMatch;
import '../../network/network_proxy_io.dart';
import '../../platform/data_dir.dart';
import '../claude_code/claude_code_translator.dart' show ClaudeTranslator;
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_sdk_tools.dart';
import '../claude_code/sdk_mcp_http_bridge.dart';
import '../extension_switches.dart';
import '../kernel_settings.dart';
import '../kernel_types.dart'
    show
        ApprovalDecision,
        ApprovalRequest,
        CommandPreview,
        DiffPreview,
        TextPreview;
import 'antigravity_account_models.dart'
    show AntigravityAccount, AntigravityTier;
import 'antigravity_accounts.dart';
import 'antigravity_cli.dart';
import 'antigravity_commands.dart';
import 'antigravity_transport.dart';

/// Starts an experimental Antigravity CLI ACP session (`agy acp --stdio`).
Future<ClaudeCodeTransport> startAntigravityAcpSession(ClaudeLaunch launch) =>
    AntigravityAcpTransport.start(launch);

/// Adapts Antigravity CLI's stdio ACP JSON-RPC 2.0 server (`agy acp --stdio`)
/// to [ClaudeCodeTransport] so [ClaudeCodeKernel] and [ClaudeTranslator] can
/// drive ACP sessions natively.
class AntigravityAcpTransport implements ClaudeCodeTransport {
  AntigravityAcpTransport._({
    required this.executable,
    required this.environment,
    required this.launch,
    this.sandbox = false,
    this.appDataDir,
    this.geminiDir,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       _sessionId = (launch.resume != null && launch.resume!.isNotEmpty)
           ? launch.resume
           : null,
       _model = AntigravityModels.cliModelIdOf(launch.model),
       _permissionMode = launch.permissionMode ?? 'default',
       _autoModeDuringPlan =
           launch.autoModeDuringPlan ??
           (launch.permissionMode == 'bypassPermissions' ||
               launch.permissionMode == 'auto'),
       _effort = _resolveInitialEffort(launch.model, launch.effort),
       _maxContextTokens = _resolveInitialContextTokens(
         launch.model,
         launch.autocompact,
       ),
       _disabledSkills = {...launch.switches.disabledSkills},
       _switches = launch.switches,
        _paths = AgentPaths.from(environment) {
    _live.add(this);
    _registerPeerRuntime();
    KernelRuntime.instance.notifyChanged();
    _initSessionState();
  }

  /// Creates an [AntigravityAcpTransport] directly for unit tests with a custom
  /// [executable], [environment], and injectable clock [now].
  @visibleForTesting
  factory AntigravityAcpTransport.forTesting({
    required String executable,
    Map<String, String> environment = const {},
    required ClaudeLaunch launch,
    bool sandbox = false,
    String? appDataDir,
    String? geminiDir,
    DateTime Function()? now,
  }) => AntigravityAcpTransport._(
    executable: executable,
    environment: environment,
    launch: launch,
    sandbox: sandbox,
    appDataDir: appDataDir,
    geminiDir: geminiDir,
    now: now,
  );

  static final Set<AntigravityAcpTransport> _live = {};
  static final Set<Future<void>> _pendingStops = {};
  static int _transportSeq = 0;

  static void _registerPeerRuntime() {
    AntigravityTransport.registerPeerRuntime(
      id: 'acp',
      activeCount: () => _live.where((t) => t._process != null).length,
      stopAll: _stopOwnAll,
      onAccountSwitched: _onAccountSwitched,
    );
  }

  static Future<void> _onAccountSwitched() async {
    for (final transport in [..._live]) {
      transport._needsAccountRespawn = true;
      if (transport._activeTurn == null) {
        await transport._stopProcess(notifyActiveTurn: false);
      }
    }
  }

  static Future<void> _stopOwnAll() async {
    final live = [..._live];
    for (final transport in live) {
      transport.close();
    }
    final pendingStops = [..._pendingStops];
    final pending = <Future<void>>[
      for (final t in live)
        if (!t._exited.isCompleted)
          t.exited.timeout(const Duration(seconds: 5), onTimeout: () {}),
      for (final stop in pendingStops)
        stop.timeout(const Duration(seconds: 5), onTimeout: () {}),
    ];
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
    KernelRuntime.instance.notifyChanged();
  }

  /// Stops all active [AntigravityAcpTransport] instances.
  static Future<void> stopAll() => _stopOwnAll();

  /// Locates `agy`, spawns `agy acp --stdio`, and returns a connected transport.
  static Future<ClaudeCodeTransport> start(ClaudeLaunch launch) async {
    if (!Directory(launch.cwd).existsSync()) {
      throw ClaudeFolderGone(launch.cwd);
    }
    unawaited(AntigravityAccounts.instance.ensureInitialized());
    _registerPeerRuntime();
    final cli = await LocalAntigravity.locate();
    final proxy = await NetworkProxy.instance.environment();
    final env = <String, String>{...cli.environment, ...proxy, ...?launch.env};
    final transport = AntigravityAcpTransport._(
      executable: cli.executable,
      environment: env,
      launch: launch,
    );
    try {
      await transport._ensureProcess();
    } on ProcessException catch (error) {
      transport.close();
      throw ClaudeUnavailable(
        '无法启动 Antigravity ACP (${cli.executable})',
        detail: error.message,
      );
    } on ClaudeUnavailable {
      transport.close();
      rethrow;
    } on Object catch (error) {
      transport.close();
      throw ClaudeUnavailable(
        '无法启动 Antigravity ACP (${cli.executable})',
        detail: '$error',
      );
    }
    return transport;
  }

  final String executable;
  final Map<String, String> environment;
  final ClaudeLaunch launch;
  final bool sandbox;
  final String? appDataDir;
  final String? geminiDir;
  final AgentPaths _paths;
  final DateTime Function() _now;

  late final StreamController<Map<String, Object?>> _messages =
      StreamController<Map<String, Object?>>.broadcast(
        onListen: _flushDeferredMessages,
      );
  final Completer<void> _exited = Completer<void>();
  final List<Map<String, Object?>> _deferredMessages = [];

  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  final List<String> _stderrLines = [];
  static const int _maxStderrLines = 60;
  int? _lastExitCode;

  String? _sessionId;
  String? _acpSessionId;
  _AcpSessionLog? _sessionLog;
  String? _pendingCustomTitle;
  bool _needsHistorySeed = false;
  bool _hasForeignSessionOnly = false;
  bool _initEmitted = false;

  String _model;
  String _permissionMode;
  bool _autoModeDuringPlan;
  String? _effort;
  int _maxContextTokens;
  Set<String> _disabledSkills;
  ExtensionSwitches _switches;
  bool _closed = false;
  bool _interrupted = false;
  bool _needsAccountRespawn = false;

  bool _supportsImagePrompt = true;
  bool _supportsSystemPromptAppend = true;
  final Set<String> _acpVariantIds = {};
  final Set<String> _acpConfigIds = {};
  String? _acpCurrentModelId;
  String? _acpCurrentModeId;
  String? _acpTierName;
  List<Map<String, Object?>>? _acpSlashCommands;

  AyteSdkMcpBridge? _sdkBridge;
  Directory? _tempImageRootDir;
  Directory? _tempImageDir;
  final Map<String, Directory> _tempImageDirs = {};
  final Set<Future<void>> _inFlightImageWrites = {};
  final Set<Future<void>> _inFlightSpawns = {};
  final Set<Future<void>> _pendingCleanups = {};
  Future<void>? _closeCleanupFuture;
  Completer<void> _sdkTurnCancelled = Completer<void>();

  String? _activeTurnUuid;
  _AcpActiveTurn? _activeTurn;
  bool _suppressingSessionLoadReplay = false;
  Future<void>? _sessionInitFuture;
  int _pendingInitControls = 0;
  ({int code, String errText})? _pendingExit;
  bool _spawnedSkipPermissions = false;

  int _rpcSeq = 0;
  final Map<Object, Completer<Map<String, Object?>>> _pendingRpc = {};
  int _askSeq = 0;
  final Map<String, Completer<ApprovalDecision?>> _pendingSdkAsks = {};
  int _hookSeq = 0;
  final Map<String, Completer<void>> _pendingHookCallbacks = {};
  final Map<String, List<({RegExp? matcher, List<String> callbackIds})>>
  _registeredHooks = {};

  final Map<String, _PendingAcpPermission> _pendingPermissions = {};
  final Map<String, _PendingAcpQuestion> _pendingQuestions = {};
  final Map<String, McpProbeResult> _mcpProbeCache = {};
  ({DateTime cachedAt, List<String> entries})? _fileIndexCache;
  Future<List<String>>? _fileIndexInFlight;

  late final String _instanceId =
      '${_now().microsecondsSinceEpoch.toRadixString(36)}-${++_transportSeq}';
  int _turnCounter = 0;
  int _imgSeq = 0;
  static int _imgDirSeq = 0;
  int _lastContextTokens = 0;

  final List<({String? uuid, Map<String, Object?> message})> _pendingTurns = [];
  bool _drainingTurns = false;

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<void> get exited => _exited.future;

  /// Current session ID (Ayte session ID or ACP session ID).
  String? get sessionId => _sessionId ?? _acpSessionId;

  @visibleForTesting
  AyteSdkMcpBridge? get sdkBridgeForTesting => _sdkBridge;

  @visibleForTesting
  int get pendingRpcCountForTesting => _pendingRpc.length;

  static int _resolveInitialContextTokens(
    String? rawModel,
    int? launchAutocompact,
  ) {
    final info = AntigravityModels.of(rawModel);
    if (info != null) {
      return info.resolveContextWindow(launchAutocompact);
    }
    if (launchAutocompact != null && launchAutocompact > 0) {
      return launchAutocompact;
    }
    return 256000;
  }

  static String? _resolveInitialEffort(String? rawModel, String? launchEffort) {
    final parsed = AntigravityModels.parseVariant(rawModel);
    if (parsed == null) return launchEffort;
    final info = parsed.model;
    if (info.effortLevels.isEmpty) return null;
    if (launchEffort != null && info.effortLevels.contains(launchEffort)) {
      return launchEffort;
    }
    return parsed.effort ?? info.defaultEffort;
  }

  String _nextTurnKey() => '$_instanceId-${++_turnCounter}';

  int _elapsedTurnMs(DateTime startedAt) =>
      math.max(0, _now().difference(startedAt).inMilliseconds);

  bool get _shouldSkipPermissions =>
      _permissionMode == 'bypassPermissions' ||
      (_permissionMode == 'plan' && _autoModeDuringPlan);

  static String _acpModeFor(String permissionMode) => switch (permissionMode) {
    'acceptEdits' => 'accept-edits',
    'auto' => 'auto',
    'plan' => 'plan',
    _ => 'default',
  };

  static String _ayteModeFromAcp(String acpMode) => switch (acpMode) {
    'accept-edits' => 'acceptEdits',
    'auto' => 'auto',
    'plan' => 'plan',
    _ => 'default',
  };

  void _initSessionState() {
    final id = _sessionId;
    if (id == null || id.isEmpty) return;

    if (launch.persist) {
      _sessionLog = _AcpSessionLog(
        paths: _paths,
        cwd: launch.cwd,
        sessionId: id,
        persist: launch.persist,
      );
    }

    final hasAgyConv = _hasAntigravityConversation(id);
    if (hasAgyConv) {
      _acpSessionId = id;
      if (launch.persist) {
        syncAntigravityTranscriptIfNeeded(
          cwd: launch.cwd,
          sessionId: id,
          paths: _paths,
          model: _model,
        );
      }
    } else if (_sessionLog?.readLastConversationId() case final boundId?
        when _hasAntigravityConversation(boundId)) {
      _acpSessionId = boundId;
      _needsHistorySeed = false;
    } else if (_sessionLog != null && File(_sessionLog!.filePath).existsSync()) {
      _acpSessionId = null;
      _needsHistorySeed = true;
      _hasForeignSessionOnly = true;
    }

    final seeded =
        AntigravityTransport.readBrainContextTokens(
          _acpSessionId ?? id,
          home: _paths.home,
        )?.contextTokens ??
        _sessionLog?.readLastContextTokens();
    if (seeded != null && seeded > 0) {
      _lastContextTokens = seeded;
    }
  }

  bool _hasAntigravityConversation(String id) {
    final home = _paths.home;
    final convDir = p.join(home, '.gemini', 'antigravity-cli', 'conversations');
    if (File(p.join(convDir, '$id.db')).existsSync() ||
        File(p.join(convDir, '$id.pb')).existsSync()) {
      return true;
    }
    final brainTranscript = p.join(
      home,
      '.gemini',
      'antigravity-cli',
      'brain',
      id,
      '.system_generated',
      'logs',
      'transcript.jsonl',
    );
    return File(brainTranscript).existsSync();
  }

  void _bindConversationId(String convId, {bool emitInitIfUnset = true}) {
    if (convId.isEmpty) return;
    _acpSessionId = convId;
    if (_sessionId == null || _sessionId!.isEmpty) {
      _sessionId = convId;
      if (emitInitIfUnset && !_initEmitted) {
        _emitInitSystemMessage();
      }
    }
    _sdkBridge?.updateSessionId(_sessionId);
    if (_sessionLog == null && launch.persist && _sessionId != null) {
      _sessionLog = _AcpSessionLog(
        paths: _paths,
        cwd: launch.cwd,
        sessionId: _sessionId!,
        persist: launch.persist,
      );
      if (_pendingCustomTitle case final title?) {
        _pendingCustomTitle = null;
        _sessionLog!.noteTitle(title);
      }
    }
    _sessionLog?.noteConversationId(convId);
  }

  void _emitInitSystemMessage() {
    if (_initEmitted) return;
    _initEmitted = true;
    _emit({
      'type': 'system',
      'subtype': 'init',
      if (_sessionId case final id? when id.isNotEmpty) 'session_id': id,
      'model': _model,
      'permissionMode': _permissionMode,
      if (_effort != null) 'effort': _effort,
    });
  }

  void _emit(Map<String, Object?> message) {
    if (_messages.isClosed) return;
    if (!_messages.hasListener) {
      _deferredMessages.add(message);
      return;
    }
    _flushDeferredMessages();
    if (!_messages.isClosed) {
      _messages.add(message);
    }
  }

  void _flushDeferredMessages() {
    if (_deferredMessages.isEmpty || _messages.isClosed || !_messages.hasListener) {
      return;
    }
    final queued = List<Map<String, Object?>>.of(_deferredMessages);
    _deferredMessages.clear();
    for (final msg in queued) {
      if (_messages.isClosed) break;
      _messages.add(msg);
    }
  }

  /// Builds CLI arguments for `agy acp --stdio`.
  @visibleForTesting
  static List<String> buildCliArguments({
    required String permissionMode,
    bool autoApproveInPlan = false,
    bool sandbox = false,
    List<String> directories = const [],
    List<String> readable = const [],
    String? tempImageRootDir,
    String? appDataDir,
    String? geminiDir,
    Map<String, String>? environment,
    bool includeKernelExtraArgs = true,
  }) {
    final addDirs = <String>[];
    final seenDirs = <String>{};
    void addDir(String dir) {
      if (dir.isEmpty) return;
      final normalized = p.normalize(dir);
      final key = Platform.isWindows ? normalized.toLowerCase() : normalized;
      if (seenDirs.add(key)) addDirs.add(dir);
    }

    for (final dir in directories) {
      addDir(dir);
    }
    for (final dir in readable) {
      if (Directory(dir).existsSync()) addDir(dir);
    }
    if (tempImageRootDir != null &&
        tempImageRootDir.isNotEmpty &&
        Directory(tempImageRootDir).existsSync()) {
      addDir(tempImageRootDir);
    }

    final effectiveSandbox =
        sandbox ||
        environment?['AGY_ACP_SANDBOX'] == '1' ||
        environment?['AGY_CLI_SANDBOX'] == '1';
    final effectiveAppData =
        (appDataDir != null && appDataDir.trim().isNotEmpty)
        ? appDataDir.trim()
        : environment?['AGY_CLI_APP_DATA_DIR']?.trim();
    final effectiveGeminiDir =
        (geminiDir != null && geminiDir.trim().isNotEmpty)
        ? geminiDir.trim()
        : environment?['AGY_CLI_GEMINI_DIR']?.trim();
    final skipPerms =
        permissionMode == 'bypassPermissions' ||
        (permissionMode == 'plan' && autoApproveInPlan);

    final args = <String>[
      'acp',
      '--stdio',
      if (effectiveSandbox) '--sandbox',
      if (skipPerms) '--dangerously-skip-permissions',
      if (effectiveAppData != null && effectiveAppData.isNotEmpty) ...[
        '--app-data-dir',
        effectiveAppData,
      ],
      if (effectiveGeminiDir != null && effectiveGeminiDir.isNotEmpty) ...[
        '--gemini-dir',
        effectiveGeminiDir,
      ],
      for (final dir in addDirs) ...['--add-dir', dir],
    ];
    if (includeKernelExtraArgs) {
      final extra = KernelSettings.extraArgsFor(antigravityBuiltinProviderId);
      if (extra.isNotEmpty) {
        args.addAll(extra);
      }
    }
    return args;
  }

  /// Builds the child process environment for `agy acp --stdio`.
  @visibleForTesting
  static Map<String, String> buildProcessEnvironment({
    required Map<String, String> baseEnvironment,
    required String model,
    required int maxContextTokens,
    Map<String, String>? launchEnv,
  }) {
    final env = AntigravityTransport.buildProcessEnvironment(
      baseEnvironment: baseEnvironment,
      model: model,
      maxContextTokens: maxContextTokens,
      extraEnv: {
        ...KernelSettings.antigravityEnvOverrides(),
        ...?launchEnv,
      },
    );
    if (launchEnv?['AGY_CLI_AUTO_COMPACT_OVERRIDE'] case final String explicit
        when explicit.isNotEmpty) {
      env['AGY_CLI_AUTO_COMPACT_OVERRIDE'] = explicit;
    }
    return env;
  }

  List<String> _buildArguments() => buildCliArguments(
    permissionMode: _permissionMode,
    autoApproveInPlan: _autoModeDuringPlan,
    sandbox: sandbox,
    directories: launch.directories,
    readable: launch.readable,
    tempImageRootDir: _tempImageRootDir?.path,
    appDataDir: appDataDir,
    geminiDir: geminiDir,
    environment: environment,
  );

  // --- ClaudeCodeTransport public API -----------------------------------------

  @override
  void write(Map<String, Object?> message) {
    if (_closed) return;
    switch (message['type']) {
      case 'control_request':
        _handleControlRequest(message);
      case 'control_response':
        _handleControlResponse(message);
      case 'user':
        _enqueueUserMessage(message);
    }
  }

  /// Convenience helper to send a plain text user message over ACP.
  void sendUserText(String text, {String? uuid}) {
    if (_closed) return;
    _enqueueUserMessage({
      'type': 'user',
      'uuid': ?uuid,
      'message': {'role': 'user', 'content': text},
    });
  }

  /// Convenience helper to send structured Claude-style content (string or
  /// list of text/image blocks) over ACP.
  void sendUserContent(Object content, {String? uuid}) {
    if (_closed) return;
    _enqueueUserMessage({
      'type': 'user',
      'uuid': ?uuid,
      'message': {'role': 'user', 'content': content},
    });
  }

  /// Convenience helper to reply to a `control_request` emitted by this
  /// transport (for example `can_use_tool` or `AskUserQuestion`).
  void sendControlResponse(
    String requestId,
    Map<String, Object?> response, {
    bool isError = false,
    String? error,
  }) {
    if (_closed) return;
    _handleControlResponse({
      'type': 'control_response',
      'response': {
        'subtype': isError ? 'error' : 'success',
        'request_id': requestId,
        if (isError) 'error': error ?? 'denied' else 'response': response,
      },
    });
  }

  /// Interrupts any active ACP prompt via `session/cancel`.
  Future<void> interrupt() async {
    if (_closed) return;
    await _performInterrupt();
  }

  void _enqueueUserMessage(Map<String, Object?> message) {
    final uuid = switch (message['uuid']) {
      final String id when id.isNotEmpty => id,
      _ => null,
    };
    _pendingTurns.add((uuid: uuid, message: message));
    if (!_drainingTurns) {
      unawaited(_drainTurnQueue());
    }
  }

  // --- Process lifecycle & JSON-RPC 2.0 ---------------------------------------

  Future<T> _trackSpawn<T>(Future<T> future) {
    _inFlightSpawns.add(future);
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        _inFlightSpawns.remove(future);
      }),
    );
    return future;
  }

  Future<void> _trackCleanup(Future<void> future) {
    _pendingCleanups.add(future);
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        _pendingCleanups.remove(future);
      }),
    );
    return future;
  }

  Future<void> _ensureBridge() => _trackSpawn(_ensureBridgeImpl());

  Future<void> _ensureBridgeImpl() async {
    if (_closed) return;
    if (launch.sdkServers.contains(ClaudeSdkTools.server) &&
        _sdkBridge == null) {
      final bridge = await AyteSdkMcpBridge.start(
        cwd: launch.cwd,
        sessionIdProvider: () => _sessionId ?? _acpSessionId,
        turnIdProvider: () => _activeTurnUuid,
        cancelledProvider: () => _sdkTurnCancelled.future,
        ask: ClaudeSdkTools.asksUser(launch.cwd) ? _askViaControlChannel : null,
        includeAntigravityAlwaysLoad: true,
        disabledTools:
            _switches.disabledTools[ClaudeSdkTools.server] ?? const {},
        serverDisabled: !_switches.serverEnabled(ClaudeSdkTools.server),
        onConversationIdObserved: _bindConversationId,
      );
      if (_closed) {
        await bridge.close(force: true);
        return;
      }
      _sdkBridge = bridge;
    }
  }

  Future<Process?> _ensureProcess() => _trackSpawn(_ensureProcessImpl());

  Future<Process?> _ensureProcessImpl() async {
    if (_closed) return null;
    if (_process != null && !_needsAccountRespawn) {
      return _process;
    }
    if (_needsAccountRespawn) {
      _needsAccountRespawn = false;
      await _stopProcess(notifyActiveTurn: false);
      if (_closed) return null;
    }
    await _ensureBridge();
    if (_closed) return null;

    final imgRoot = Directory(
      p.join(DataDirectory.current.cacheDir, 'agy-img'),
    );
    try {
      if (!imgRoot.existsSync()) {
        await imgRoot.create(recursive: true);
      }
      if (imgRoot.existsSync()) {
        _tempImageRootDir = imgRoot;
      }
    } on Object {
      // Best-effort temp image root creation.
    }
    if (_closed) return null;

    final args = _buildArguments();
    final procEnv = buildProcessEnvironment(
      baseEnvironment: environment,
      model: _model,
      maxContextTokens: _maxContextTokens,
      launchEnv: launch.env,
    );

    final process = await Process.start(
      executable,
      args,
      workingDirectory: launch.cwd,
      environment: procEnv,
    );
    if (_closed) {
      await _terminateProcessTree(process);
      await _awaitProcessExitBounded(process);
      return null;
    }

    _process = process;
    _lastExitCode = null;
    _pendingExit = null;
    _spawnedSkipPermissions = _shouldSkipPermissions;
    _sessionInitFuture = null;
    KernelRuntime.instance.notifyChanged();

    _stdoutSub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) => _onStdoutLine(process, line),
          onError: (Object e) => _onStderrLine('$e'),
        );
    _stderrSub = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          _onStderrLine,
          onError: (Object e) => _onStderrLine('$e'),
        );

    unawaited(
      process.exitCode.then((code) {
        if (identical(_process, process)) {
          _onProcessExited(process, code);
        }
      }),
    );
    return process;
  }

  void _onStderrLine(String line) {
    final trimmed = line.trimRight();
    if (trimmed.isEmpty) return;
    _stderrLines.add(trimmed);
    if (_stderrLines.length > _maxStderrLines) {
      _stderrLines.removeAt(0);
    }
    _activeTurn?.handleStderr(trimmed);
  }

  String get _stderrSummary => _stderrLines.join('\n').trim();

  void _onProcessExited(Process process, int code) {
    if (!identical(_process, process)) return;
    _process = null;
    _lastExitCode = code;
    KernelRuntime.instance.notifyChanged();
    unawaited(_stdoutSub?.cancel());
    unawaited(_stderrSub?.cancel());
    _stdoutSub = null;
    _stderrSub = null;

    final errText = _stderrSummary;
    final reason = errText.isNotEmpty
        ? errText
        : 'Antigravity ACP 退出（代码 $code）';
    _failAllPendingRpc(reason);
    _cancelPendingPermissions(notifyAcp: false);
    _cancelPendingQuestions();
    _activeTurn?.handleProcessExit(code, errText);

    _pendingExit = (code: code, errText: errText);
    _maybeFinalizeExitedStream();
  }

  void _maybeFinalizeExitedStream() {
    final pending = _pendingExit;
    if (pending == null || _pendingInitControls > 0) return;
    _pendingExit = null;
    if (!_closed && !_messages.isClosed) {
      _emit(
        ClaudeExit.message(
          pending.code,
          pending.errText,
          executable: executable,
        ),
      );
      unawaited(_messages.close());
    }
    if (!_exited.isCompleted) {
      _exited.complete();
    }
  }

  Future<Map<String, Object?>> _sendRpc(
    String method,
    Map<String, Object?> params, {
    Duration? timeout,
    void Function(Object rpcId)? onIdAssigned,
  }) async {
    final proc = _process;
    if (_closed || proc == null) {
      throw _AcpRpcException(-32000, _stderrSummary.isNotEmpty
          ? _stderrSummary
          : 'Antigravity ACP 进程未运行');
    }
    final id = ++_rpcSeq;
    onIdAssigned?.call(id);
    final completer = Completer<Map<String, Object?>>();
    _pendingRpc[id] = completer;

    final payload = jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });
    try {
      proc.stdin.writeln(payload);
      await proc.stdin.flush();
    } on Object catch (error) {
      _pendingRpc.remove(id);
      throw _AcpRpcException(-32000, '写入 ACP stdin 失败：$error');
    }

    if (timeout == null) {
      return completer.future;
    }
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pendingRpc.remove(id);
        throw _AcpRpcException(
          -32001,
          '$method 超时（${timeout.inSeconds}s）'
          '${_stderrSummary.isNotEmpty ? '\n$_stderrSummary' : ''}',
        );
      },
    );
  }

  void _sendNotification(String method, Map<String, Object?> params) {
    final proc = _process;
    if (_closed || proc == null) return;
    try {
      proc.stdin.writeln(
        jsonEncode({'jsonrpc': '2.0', 'method': method, 'params': params}),
      );
      unawaited(proc.stdin.flush().catchError((Object _) {}));
    } on Object {
      // Best-effort notification.
    }
  }

  void _sendJsonRpcResult(Object id, Map<String, Object?> result) {
    final proc = _process;
    if (_closed || proc == null) return;
    try {
      proc.stdin.writeln(
        jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      );
      unawaited(proc.stdin.flush().catchError((Object _) {}));
    } on Object {
      // Ignore broken pipe.
    }
  }

  void _sendJsonRpcError(Object id, int code, String message) {
    final proc = _process;
    if (_closed || proc == null) return;
    try {
      proc.stdin.writeln(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': code, 'message': message},
        }),
      );
      unawaited(proc.stdin.flush().catchError((Object _) {}));
    } on Object {
      // Ignore broken pipe.
    }
  }

  void _failAllPendingRpc(String reason) {
    if (_pendingRpc.isEmpty) return;
    final entries = [..._pendingRpc.entries];
    _pendingRpc.clear();
    for (final entry in entries) {
      if (!entry.value.isCompleted) {
        entry.value.completeError(_AcpRpcException(-32000, reason));
      }
    }
  }

  void _onStdoutLine(Process process, String line) {
    if (!identical(_process, process) || _closed) return;
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      _onStderrLine(trimmed);
      return;
    }
    if (decoded is! Map) return;
    final msg = decoded.cast<String, Object?>();

    final hasMethod = msg['method'] is String;
    final hasId = msg.containsKey('id') && msg['id'] != null;

    if (!hasMethod && hasId) {
      final completer = _pendingRpc.remove(msg['id']);
      if (completer == null || completer.isCompleted) return;
      if (msg['error'] case final Map err) {
        final code = (err['code'] as num?)?.toInt() ?? -32603;
        final message = '${err['message'] ?? 'ACP error'}';
        completer.completeError(_AcpRpcException(code, message, data: err['data']));
      } else {
        final result = (msg['result'] as Map?)?.cast<String, Object?>() ?? const {};
        completer.complete(result);
      }
      return;
    }

    if (hasMethod && hasId) {
      _handleAcpServerRequest(
        msg['id']!,
        msg['method'] as String,
        (msg['params'] as Map?)?.cast<String, Object?>() ?? const {},
      );
      return;
    }

    if (hasMethod) {
      _handleAcpNotification(
        msg['method'] as String,
        (msg['params'] as Map?)?.cast<String, Object?>() ?? const {},
      );
    }
  }

  // --- ACP Handshake (initialize + session/new or session/load) ---------------

  Future<void> _ensureSession() {
    if (_closed) {
      return Future.error(_AcpRpcException(-32000, 'Transport closed'));
    }
    if (_lastExitCode != null && _process == null) {
      final err = _stderrSummary.isNotEmpty
          ? _stderrSummary
          : 'Antigravity ACP 退出（代码 $_lastExitCode）';
      return Future.error(_AcpRpcException(-32000, err));
    }
    if (_sessionInitFuture case final existing?) {
      return existing;
    }
    final future = _runSessionHandshake();
    _sessionInitFuture = future;
    future.catchError((Object _) {
      if (identical(_sessionInitFuture, future)) {
        _sessionInitFuture = null;
      }
    });
    return future;
  }

  Future<void> _runSessionHandshake() async {
    final proc = await _ensureProcess();
    if (_closed || proc == null) {
      throw _AcpRpcException(
        -32000,
        _stderrSummary.isNotEmpty
            ? _stderrSummary
            : 'Antigravity ACP 进程未启动',
      );
    }

    final initResult = await _sendRpc('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': const {
        'fs': {'readTextFile': false, 'writeTextFile': false},
        'terminal': false,
      },
      'clientInfo': const {'name': 'ayte', 'version': agentVersion},
    }, timeout: const Duration(seconds: 25));

    _parseInitializeCapabilities(initResult);

    final mcpServers = _buildAcpMcpServers();
    final meta = _buildSessionMeta();
    final resumeId = _acpSessionId ?? (_hasForeignSessionOnly ? null : _sessionId);

    Map<String, Object?> sessionResult;
    if (resumeId != null && resumeId.isNotEmpty) {
      _suppressingSessionLoadReplay = true;
      try {
        sessionResult = await _sendRpc('session/load', {
          'sessionId': resumeId,
          'cwd': launch.cwd,
          'mcpServers': mcpServers,
          if (meta.isNotEmpty) '_meta': meta,
        }, timeout: const Duration(seconds: 25));
      } on _AcpRpcException catch (error) {
        if (_hasForeignSessionOnly && _isSessionMissingError(error.message)) {
          _needsHistorySeed = true;
          sessionResult = await _sendRpc('session/new', {
            'cwd': launch.cwd,
            'mcpServers': mcpServers,
            if (meta.isNotEmpty) '_meta': meta,
          }, timeout: const Duration(seconds: 25));
        } else {
          rethrow;
        }
      } finally {
        _suppressingSessionLoadReplay = false;
      }
    } else {
      sessionResult = await _sendRpc('session/new', {
        'cwd': launch.cwd,
        'mcpServers': mcpServers,
        if (meta.isNotEmpty) '_meta': meta,
      }, timeout: const Duration(seconds: 25));
    }

    _applySessionResult(sessionResult);
    await _syncInitialModelAndMode();
  }

  static bool _isSessionMissingError(String msg) {
    final lower = msg.toLowerCase();
    return lower.contains('not found') ||
        lower.contains('failed to load session') ||
        lower.contains('permission_denied') ||
        lower.contains('no conversation');
  }

  void _parseInitializeCapabilities(Map<String, Object?> result) {
    final caps = (result['agentCapabilities'] as Map?)?.cast<String, Object?>();
    if (caps == null) return;
    final promptCaps =
        (caps['promptCapabilities'] as Map?)?.cast<String, Object?>();
    if (promptCaps != null && promptCaps['image'] is bool) {
      _supportsImagePrompt = promptCaps['image'] as bool;
    }
    final meta = (caps['_meta'] as Map?)?.cast<String, Object?>();
    final agy = (meta?['antigravity'] as Map?)?.cast<String, Object?>();
    final sysPrompt =
        (agy?['systemPrompt'] as Map?)?.cast<String, Object?>();
    if (sysPrompt != null && sysPrompt['append'] is bool) {
      _supportsSystemPromptAppend = sysPrompt['append'] as bool;
    }
  }

  List<Map<String, Object?>> _buildAcpMcpServers() {
    final servers = <Map<String, Object?>>[];
    if (_sdkBridge != null && _switches.serverEnabled(ClaudeSdkTools.server)) {
      servers.add({
        'type': 'http',
        'name': ClaudeSdkTools.server,
        'url': _sdkBridge!.endpointUri.toString(),
        'headers': [
          {'name': 'Authorization', 'value': 'Bearer ${_sdkBridge!.token}'},
        ],
      });
    }
    return servers;
  }

  Map<String, Object?> _buildSessionMeta() {
    final instructions = _supportsSystemPromptAppend
        ? AntigravityTransport.buildSessionInstructions(
            launch: launch,
            sdkInstructions: ClaudeSdkTools.instructionsFor(launch.cwd),
          )
        : null;

    final addDirs = <String>[];
    final seenDirs = <String>{};
    void addDir(String dir) {
      if (dir.isEmpty) return;
      final normalized = p.normalize(dir);
      final key = Platform.isWindows ? normalized.toLowerCase() : normalized;
      if (seenDirs.add(key)) addDirs.add(dir);
    }

    for (final d in launch.directories) {
      addDir(d);
    }
    for (final d in launch.readable) {
      if (Directory(d).existsSync()) addDir(d);
    }
    if (_tempImageRootDir case final dir? when dir.existsSync()) {
      addDir(dir.path);
    }

    final agyMeta = <String, Object?>{
      if (instructions != null && instructions.isNotEmpty)
        'systemPrompt': {'append': instructions},
      if (addDirs.isNotEmpty) 'additionalDirectories': addDirs,
      if (_autoModeDuringPlan) 'autoReview': true,
    };
    if (agyMeta.isEmpty) return const {};
    return {'antigravity': agyMeta};
  }

  void _applySessionResult(Map<String, Object?> result) {
    final sid = result['sessionId'] as String?;
    if (sid != null && sid.isNotEmpty) {
      _bindConversationId(sid, emitInitIfUnset: false);
    }

    _acpVariantIds.clear();
    if (result['models'] case final Map models) {
      if (models['currentModelId'] case final String cur when cur.isNotEmpty) {
        _acpCurrentModelId = cur;
      }
      if (models['availableModels'] case final List list) {
        for (final item in list) {
          if (item is Map && item['modelId'] is String) {
            final id = (item['modelId'] as String).trim();
            if (id.isNotEmpty) _acpVariantIds.add(id);
          }
        }
      }
    }

    if (result['modes'] case final Map modes) {
      if (modes['currentModeId'] case final String cur when cur.isNotEmpty) {
        _acpCurrentModeId = cur;
      }
    }

    _acpConfigIds.clear();
    if (result['configOptions'] case final List opts) {
      for (final opt in opts) {
        if (opt is Map && opt['id'] is String) {
          _acpConfigIds.add(opt['id'] as String);
        }
      }
    }

    if (result['_meta'] case final Map meta) {
      if (meta['antigravity'] case final Map agy) {
        if (agy['tier'] case final Map tier) {
          if (tier['name'] case final String name when name.trim().isNotEmpty) {
            _acpTierName = name.trim();
          }
        }
      }
    }
  }

  Future<void> _syncInitialModelAndMode() async {
    final sid = _acpSessionId;
    if (sid == null || sid.isEmpty || _closed) return;

    final rawRequested = launch.model;
    final hasExplicitModel =
        rawRequested != null &&
        rawRequested.isNotEmpty &&
        rawRequested != 'default';
    if (hasExplicitModel || _effort != null) {
      await _applyModelAndEffortToAcp(
        model: _model,
        effort: _effort,
      );
    }

    final targetMode = _acpModeFor(_permissionMode);
    if (targetMode != (_acpCurrentModeId ?? 'default')) {
      try {
        await _sendRpc('session/set_mode', {
          'sessionId': sid,
          'modeId': targetMode,
        }, timeout: const Duration(seconds: 10));
        _acpCurrentModeId = targetMode;
      } on Object {
        // Best-effort mode sync.
      }
    }
  }

  Future<void> _applyModelAndEffortToAcp({
    required String model,
    required String? effort,
  }) async {
    final sid = _acpSessionId;
    if (sid == null || sid.isEmpty || _closed) return;

    final bareModel = AntigravityModels.bareModelId(model);
    final candidateVariant =
        (effort != null && effort.isNotEmpty) ? '$bareModel-$effort' : model;

    if (_acpVariantIds.contains(candidateVariant)) {
      if (candidateVariant == _acpCurrentModelId) return;
      try {
        await _sendRpc('session/set_model', {
          'sessionId': sid,
          'modelId': candidateVariant,
        }, timeout: const Duration(seconds: 10));
        _acpCurrentModelId = candidateVariant;
        return;
      } on Object {
        // Fall through to config option fallback.
      }
    } else if (_acpVariantIds.contains(model)) {
      if (model == _acpCurrentModelId) return;
      try {
        await _sendRpc('session/set_model', {
          'sessionId': sid,
          'modelId': model,
        }, timeout: const Duration(seconds: 10));
        _acpCurrentModelId = model;
        if (effort == null) return;
      } on Object {
        // Fall through to config option fallback.
      }
    }

    if (_acpConfigIds.isEmpty || _acpConfigIds.contains('model')) {
      try {
        await _sendRpc('session/set_config_option', {
          'sessionId': sid,
          'configId': 'model',
          'value': bareModel,
        }, timeout: const Duration(seconds: 10));
      } on Object {
        if (model.isNotEmpty && model != 'default') {
          try {
            await _sendRpc('session/set_model', {
              'sessionId': sid,
              'modelId': candidateVariant,
            }, timeout: const Duration(seconds: 10));
          } on Object {
            // Ignore unsupported model change on older builds.
          }
        }
      }
    }

    if (effort != null &&
        effort.isNotEmpty &&
        (_acpConfigIds.isEmpty || _acpConfigIds.contains('thought_level'))) {
      try {
        await _sendRpc('session/set_config_option', {
          'sessionId': sid,
          'configId': 'thought_level',
          'value': effort,
        }, timeout: const Duration(seconds: 10));
      } on Object {
        // Some models (e.g. orchestrator) have fixed thought level.
      }
    }
  }

  // --- Incoming ACP notifications & server->client requests -------------------

  void _handleAcpNotification(String method, Map<String, Object?> params) {
    if (method != 'session/update') return;
    if (params['sessionId'] case final String sid when sid.isNotEmpty) {
      if (_acpSessionId == null || _acpSessionId!.isEmpty) {
        _bindConversationId(sid, emitInitIfUnset: false);
      }
    }
    final update = (params['update'] as Map?)?.cast<String, Object?>();
    if (update == null) return;
    final kind = update['sessionUpdate'] as String? ?? '';

    switch (kind) {
      case 'available_commands_update':
        _handleAvailableCommandsUpdate(update);
      case 'usage_update':
        _handleUsageUpdate(update);
      case 'current_mode_update':
        if (update['currentModeId'] case final String modeId
            when modeId.isNotEmpty) {
          _acpCurrentModeId = modeId;
          final mapped = _ayteModeFromAcp(modeId);
          if (_permissionMode != 'bypassPermissions' &&
              mapped != _permissionMode) {
            _permissionMode = mapped;
            _emit({
              'type': 'system',
              'subtype': 'status',
              'permissionMode': _permissionMode,
            });
          }
        }
      case 'config_option_update':
        _handleConfigOptionUpdate(update);
      case 'session_info_update':
        if (update['title'] case final String title
            when title.trim().isNotEmpty) {
          final clean = title.trim();
          _emit({
            'type': 'system',
            'subtype': 'session_title_changed',
            'title': clean,
          });
          _sessionLog?.noteTitle(clean);
        }
      case 'agent_thought_chunk':
        if (_suppressingSessionLoadReplay) return;
        final text = _extractChunkText(update['content']);
        if (text.isNotEmpty) {
          _activeTurn?.handleThoughtDelta(text);
        }
      case 'agent_message_chunk':
        if (_suppressingSessionLoadReplay) return;
        if (_pendingQuestions.isNotEmpty) {
          // `agy acp` emits a plain-text CLI menu (`\nPick one\n- [1] A...`)
          // while `ask_question` is pending; Ayte shows the AskUserQuestion UI.
          return;
        }
        final text = _extractChunkText(update['content']);
        if (text.isNotEmpty) {
          _activeTurn?.handleTextDelta(text);
        }
      case 'tool_call' || 'tool_call_update':
        if (_suppressingSessionLoadReplay) return;
        _activeTurn?.handleToolUpdate(update);
      case 'plan':
        if (_suppressingSessionLoadReplay) return;
        _activeTurn?.handlePlanUpdate(update);
      case 'user_message_chunk':
        // Ignored during session/load replay and live turns (Ayte renders its own user bubble).
        break;
    }
  }

  static String _extractChunkText(Object? rawContent) {
    if (rawContent is String) return rawContent;
    if (rawContent is Map) {
      final type = rawContent['type'];
      if (type == null || type == 'text') {
        return '${rawContent['text'] ?? ''}';
      }
      if (type == 'content' && rawContent['content'] is Map) {
        return _extractChunkText(rawContent['content']);
      }
    }
    return '';
  }

  void _handleAvailableCommandsUpdate(Map<String, Object?> update) {
    final rawList = update['availableCommands'];
    if (rawList is! List) return;
    final parsed = <Map<String, Object?>>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final name = '${item['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final cleanName = name.startsWith('/') ? name.substring(1).trim() : name;
      if (cleanName.isEmpty || _disabledSkills.contains(cleanName)) continue;
      final desc = '${item['description'] ?? ''}'.trim();
      final hint = (item['input'] is Map)
          ? '${(item['input'] as Map)['hint'] ?? ''}'.trim()
          : '${item['argumentHint'] ?? ''}'.trim();
      parsed.add({
        'name': cleanName,
        'description': desc,
        if (hint.isNotEmpty) 'argumentHint': hint,
      });
    }
    if (parsed.isEmpty) return;
    _acpSlashCommands = parsed;
    if (_initEmitted) {
      unawaited(_emitCommandsChanged());
    }
  }

  void _handleUsageUpdate(Map<String, Object?> update) {
    final used = (update['used'] as num?)?.round();
    final size = (update['size'] as num?)?.round();
    if (used != null && used >= 0) {
      if (used > 0 || _lastContextTokens == 0) {
        _lastContextTokens = used;
      }
      _activeTurn?.recordContextUsage(used, rawMaxTokens: size);
    }
  }

  void _handleConfigOptionUpdate(Map<String, Object?> update) {
    final opts = update['configOptions'];
    if (opts is! List) return;
    for (final raw in opts) {
      if (raw is! Map) continue;
      final id = raw['id'];
      final val = raw['currentValue'];
      if (id is! String || val is! String || val.isEmpty) continue;
      _acpConfigIds.add(id);
      switch (id) {
        case 'model':
          _model = AntigravityModels.cliModelIdOf(val);
        case 'thought_level':
          _effort = val;
        case 'mode':
          _acpCurrentModeId = val;
      }
    }
  }

  void _handleAcpServerRequest(
    Object rpcId,
    String method,
    Map<String, Object?> params,
  ) {
    if (_closed || _interrupted) {
      if (method == 'session/request_permission') {
        _sendJsonRpcResult(rpcId, {
          'outcome': {'outcome': 'cancelled'},
        });
      } else {
        _sendJsonRpcError(rpcId, -32000, 'Session cancelled or closed');
      }
      return;
    }

    if (method == 'session/request_permission') {
      _handlePermissionRequest(rpcId, params);
      return;
    }

    _sendJsonRpcError(rpcId, -32601, 'Unsupported ACP client method: $method');
  }

  void _handlePermissionRequest(Object rpcId, Map<String, Object?> params) {
    final toolCall =
        (params['toolCall'] as Map?)?.cast<String, Object?>() ?? const {};
    final optionsRaw = params['options'] as List? ?? const [];
    final options = <({String optionId, String name, String kind})>[
      for (final raw in optionsRaw)
        if (raw is Map && raw['optionId'] is String)
          (
            optionId: raw['optionId'] as String,
            name: '${raw['name'] ?? raw['optionId']}',
            kind: '${raw['kind'] ?? ''}',
          ),
    ];

    final toolCallId =
        (toolCall['toolCallId'] as String?) ?? 'acp-perm-${++_askSeq}';
    final turn = _activeTurn;
    late final ({
      String name,
      Map<String, Object?> input,
      Map<String, Object?>? structuredResult,
    })
    mapped;
    if (turn != null) {
      mapped = turn.ensureToolStartedFromUpdate(toolCall, overrideId: toolCallId);
    } else {
      final rawName = _resolveAcpToolName(toolCall);
      final rawArgs = _resolveAcpToolParams(toolCall);
      mapped = mapAcpTool(
        rawName,
        rawArgs,
        '',
        defaultCwd: launch.cwd,
        diffContent: _extractDiffFromContent(toolCall['content']),
        locations: toolCall['locations'],
        title: toolCall['title'] as String?,
      );
    }

    if (_permissionMode == 'bypassPermissions' &&
        mapped.name != 'AskUserQuestion') {
      final allowOpt = _selectPermissionOption(options, allow: true, always: false);
      if (allowOpt != null) {
        _sendJsonRpcResult(rpcId, {
          'outcome': {'outcome': 'selected', 'optionId': allowOpt},
        });
      } else {
        _sendJsonRpcResult(rpcId, {
          'outcome': {'outcome': 'cancelled'},
        });
      }
      return;
    }

    final reqId = 'agy-acp-perm-${++_askSeq}';
    _pendingPermissions[reqId] = _PendingAcpPermission(
      rpcId: rpcId,
      toolCallId: toolCallId,
      mappedName: mapped.name,
      options: options,
    );

    final alwaysOpt = _findOptionByKind(options, const ['allow_always']);
    final title = toolCall['title'] as String?;
    final description = switch (mapped.name) {
      'Bash' => mapped.input['description'] as String? ?? title,
      'Edit' || 'MultiEdit' || 'Write' =>
        mapped.input['file_path'] as String? ?? title,
      _ => title,
    };

    _emit({
      'type': 'control_request',
      'request_id': reqId,
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': mapped.name,
        'display_name': title?.isNotEmpty == true ? title! : mapped.name,
        if (description != null && description.isNotEmpty)
          'description': description,
        'input': mapped.input,
        'tool_use_id': toolCallId,
        if (alwaysOpt != null)
          'permission_suggestions': [
            {
              'type': 'addRules',
              'rules': [
                {'toolName': mapped.name, 'ruleContent': alwaysOpt.name},
              ],
            },
          ],
      },
    });
  }

  static ({String optionId, String name, String kind})? _findOptionByKind(
    List<({String optionId, String name, String kind})> options,
    List<String> kinds,
  ) {
    for (final k in kinds) {
      for (final opt in options) {
        if (opt.kind == k) return opt;
      }
    }
    return null;
  }

  static String? _selectPermissionOption(
    List<({String optionId, String name, String kind})> options, {
    required bool allow,
    required bool always,
  }) {
    if (options.isEmpty) return allow ? 'allow' : 'deny';
    if (allow) {
      final preferred = always
          ? _findOptionByKind(options, const ['allow_always', 'allow_once'])
          : _findOptionByKind(options, const ['allow_once', 'allow_always']);
      if (preferred != null) return preferred.optionId;
      for (final opt in options) {
        if (opt.kind.startsWith('allow') ||
            opt.optionId.toLowerCase().contains('allow')) {
          return opt.optionId;
        }
      }
      return options.first.optionId;
    }
    final rejected = _findOptionByKind(
      options,
      const ['reject_once', 'reject_always'],
    );
    if (rejected != null) return rejected.optionId;
    for (final opt in options) {
      if (opt.kind.startsWith('reject') ||
          opt.optionId.toLowerCase().contains('deny') ||
          opt.optionId.toLowerCase().contains('reject')) {
        return opt.optionId;
      }
    }
    return null;
  }

  void _openAskQuestionControl({
    required String toolCallId,
    required Map<String, Object?> normalizedInput,
  }) {
    if (_closed || _interrupted) return;
    if (_pendingQuestions.values.any((q) => q.toolCallId == toolCallId)) {
      return;
    }
    final reqId = 'agy-acp-ask-${++_askSeq}';
    _pendingQuestions[reqId] = _PendingAcpQuestion(
      requestId: reqId,
      toolCallId: toolCallId,
      input: normalizedInput,
    );
    _emit({
      'type': 'control_request',
      'request_id': reqId,
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'input': normalizedInput,
        'tool_use_id': toolCallId,
      },
    });
  }

  void _cancelPendingPermissions({required bool notifyAcp}) {
    if (_pendingPermissions.isEmpty) return;
    for (final MapEntry(key: reqId, value: pending)
        in [..._pendingPermissions.entries]) {
      _pendingPermissions.remove(reqId);
      if (notifyAcp) {
        _sendJsonRpcResult(pending.rpcId, {
          'outcome': {'outcome': 'cancelled'},
        });
      }
      _emit({'type': 'control_cancel_request', 'request_id': reqId});
    }
  }

  void _cancelPendingQuestions() {
    if (_pendingQuestions.isEmpty) return;
    for (final reqId in [..._pendingQuestions.keys]) {
      _pendingQuestions.remove(reqId);
      _emit({'type': 'control_cancel_request', 'request_id': reqId});
    }
  }

  // --- Claude control channel -------------------------------------------------

  static const Set<String> _validPermissionModes = {
    'default',
    'acceptEdits',
    'auto',
    'dontAsk',
    'plan',
    'bypassPermissions',
  };

  void _handleControlRequest(Map<String, Object?> message) {
    final requestId = message['request_id'] as String?;
    final request = (message['request'] as Map?)?.cast<String, Object?>();
    if (requestId == null || request == null) return;
    final subtype = request['subtype'] as String? ?? '';

    switch (subtype) {
      case 'initialize':
        unawaited(_handleInitialize(requestId, request));
      case 'set_permission_mode':
        unawaited(_handleSetPermissionMode(requestId, request));
      case 'set_model':
        unawaited(_handleSetModel(requestId, request));
      case 'apply_flag_settings':
        unawaited(_handleApplyFlagSettings(requestId, request));
      case 'get_settings':
        _respondControlSuccess(requestId, {
          'applied': {
            'model': AntigravityModels.bareModelId(_model),
            if (_effort != null) 'effort': _effort,
            'contextWindow': _maxContextTokens,
          },
        });
      case 'rename_session':
        if (request['title'] case final String title
            when title.trim().isNotEmpty) {
          final trimmed = title.trim();
          if (_sessionLog != null) {
            _sessionLog!.noteTitle(trimmed);
          } else {
            _pendingCustomTitle = trimmed;
          }
        }
        _respondControlSuccess(requestId);
      case 'get_context_usage':
        _handleGetContextUsage(requestId);
      case 'interrupt':
        unawaited(_handleInterruptControl(requestId));
      case 'cancel_async_message':
        _handleCancelAsyncMessage(requestId, request);
      case 'get_usage':
        unawaited(_handleGetUsage(requestId));
      case 'file_suggestions':
        unawaited(_handleFileSuggestions(requestId, request));
      case 'mcp_status':
        unawaited(_handleMcpStatus(requestId));
      case 'mcp_toggle':
        unawaited(_handleMcpToggle(requestId, request));
      case 'mcp_reconnect' || 'reconnect_mcp':
        unawaited(_handleMcpReconnect(requestId, request));
      case 'mcp_authenticate':
        unawaited(_handleMcpAuthenticate(requestId, request));
      case 'rewind_conversation':
        _respondControlSuccess(requestId, const {
          'rewound': false,
          'error': 'Antigravity CLI does not support conversation rewind.',
          'reason': 'unsupported',
        });
      case 'rewind_files':
        _respondControlSuccess(requestId, const {
          'canRewind': false,
          'error': 'Antigravity CLI does not support file checkpoint rewind.',
        });
      case 'stop_task':
        _respondControlError(
          requestId,
          'Antigravity CLI does not support stopping individual background tasks.',
        );
      case 'background_tasks':
        _respondControlError(
          requestId,
          'Antigravity CLI does not support moving foreground tools to background.',
        );
      case 'get_hooks_listing':
        unawaited(_handleGetHooksListing(requestId));
      default:
        _respondControlSuccess(requestId);
    }
  }

  void _respondControlSuccess(
    String requestId, [
    Map<String, Object?> payload = const {},
  ]) {
    if (_closed || _messages.isClosed) return;
    _emit({
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': requestId,
        'response': payload,
      },
    });
  }

  void _respondControlError(String requestId, String error) {
    if (_closed || _messages.isClosed) return;
    _emit({
      'type': 'control_response',
      'response': {
        'subtype': 'error',
        'request_id': requestId,
        'error': error,
      },
    });
  }

  Future<void> _handleInitialize(
    String requestId,
    Map<String, Object?> request,
  ) async {
    _pendingInitControls++;
    try {
      _parseInitializeHooks(request['hooks']);
      try {
        await _ensureSession();
      } on Object catch (error) {
        if (_closed) return;
        final detail = _stderrSummary;
        final errMsg = detail.isNotEmpty && !'$error'.contains(detail)
            ? '$error\n$detail'
            : '$error';
        _respondControlError(requestId, errMsg);
        return;
      }
      if (_closed) return;
      if (_pendingExit case final exitInfo?) {
        final errMsg = exitInfo.errText.isNotEmpty
            ? exitInfo.errText
            : 'Antigravity ACP 退出（代码 ${exitInfo.code}）';
        _respondControlError(requestId, errMsg);
        return;
      }

      final commands = await _loadCommands();
      if (_closed) return;
      if (_pendingExit case final exitInfo?) {
        final errMsg = exitInfo.errText.isNotEmpty
            ? exitInfo.errText
            : 'Antigravity ACP 退出（代码 ${exitInfo.code}）';
        _respondControlError(requestId, errMsg);
        return;
      }
      final models = AntigravityModels.current;
      _respondControlSuccess(requestId, {
        'account': {'subscriptionType': _acpTierName ?? 'Antigravity CLI'},
        'models': [
          for (final m in models)
            {
              'value': m.id,
              'displayName': m.label,
              'description': m.description,
              'supportsEffort': m.effortLevels.isNotEmpty,
              'supportedEffortLevels': m.effortLevels,
              'supportsAutoMode': true,
            },
        ],
        'commands': commands,
      });
      _emitInitSystemMessage();
    } finally {
      _pendingInitControls--;
      _maybeFinalizeExitedStream();
    }
  }

  Future<void> _handleSetPermissionMode(
    String requestId,
    Map<String, Object?> request,
  ) async {
    final rawMode = request['mode'];
    final mode = rawMode is String ? rawMode.trim() : '';
    if (!_validPermissionModes.contains(mode)) {
      _respondControlError(requestId, 'Unsupported permission mode: $rawMode');
      return;
    }
    _permissionMode = mode;
    if (mode != 'plan') {
      _autoModeDuringPlan = mode == 'bypassPermissions' || mode == 'auto';
    }
    if (_activeTurn == null &&
        _process != null &&
        _spawnedSkipPermissions != _shouldSkipPermissions) {
      await _stopProcess(notifyActiveTurn: false);
    } else if (_acpSessionId != null && _process != null) {
      final acpMode = _acpModeFor(mode);
      try {
        await _sendRpc('session/set_mode', {
          'sessionId': _acpSessionId!,
          'modeId': acpMode,
        }, timeout: const Duration(seconds: 10));
        _acpCurrentModeId = acpMode;
      } on Object {
        // Ignore if session isn't active yet.
      }
    }
    if (_closed) return;
    _respondControlSuccess(requestId, {'mode': _permissionMode});
    _emit({
      'type': 'system',
      'subtype': 'status',
      'permissionMode': _permissionMode,
    });
  }

  Future<void> _handleSetModel(
    String requestId,
    Map<String, Object?> request,
  ) async {
    if (request['model'] case final String model) {
      final parsed = AntigravityModels.parseVariant(model);
      _model =
          parsed?.model.effectiveCliModel ??
          AntigravityModels.cliModelIdOf(model);
      if (parsed != null) {
        if (parsed.model.effortLevels.isEmpty) {
          _effort = null;
        } else if (_effort == null ||
            !parsed.model.effortLevels.contains(_effort)) {
          _effort = parsed.effort ?? parsed.model.defaultEffort;
        }
        _maxContextTokens = parsed.model.resolveContextWindow(
          _maxContextTokens,
        );
      }
      if (_acpSessionId != null && _process != null) {
        await _applyModelAndEffortToAcp(model: _model, effort: _effort);
      }
    }
    if (_closed) return;
    _respondControlSuccess(requestId);
  }

  Future<void> _handleApplyFlagSettings(
    String requestId,
    Map<String, Object?> request,
  ) async {
    var skillsChanged = false;
    var effortChanged = false;
    var contextChanged = false;
    if (request['settings'] case final Map settings) {
      final info = AntigravityModels.of(_model);
      if (settings['effortLevel'] case final String effort) {
        final nextEffort = (info == null || info.effortLevels.contains(effort))
            ? effort
            : null;
        if (nextEffort != _effort) {
          _effort = nextEffort;
          effortChanged = true;
        }
      }
      if (settings['contextWindow'] case final num tokens
          when tokens.toInt() > 0) {
        final requested = tokens.toInt();
        final nextTokens = info != null
            ? info.resolveContextWindow(requested)
            : requested;
        if (nextTokens != _maxContextTokens) {
          _maxContextTokens = nextTokens;
          contextChanged = true;
        }
      }
      if (settings['useAutoModeDuringPlan'] case final bool useAuto) {
        _autoModeDuringPlan = useAuto;
      }
      if (settings.containsKey('skillOverrides')) {
        final nextDisabled = <String>{};
        if (settings['skillOverrides'] case final Map overrides) {
          for (final MapEntry(:key, :value) in overrides.entries) {
            if (key is String && value == 'off') {
              nextDisabled.add(key);
            }
          }
        }
        if (nextDisabled.length != _disabledSkills.length ||
            !nextDisabled.containsAll(_disabledSkills)) {
          _disabledSkills = nextDisabled;
          skillsChanged = true;
        }
      }
      if (settings.containsKey('permissions')) {
        final perms = settings['permissions'];
        final deny = perms is Map
            ? (perms['deny'] as List?)?.whereType<String>().toList() ??
                  const <String>[]
            : const <String>[];
        _switches = _switchesFromDenyRules(deny, previous: _switches);
        _sdkBridge?.updateDisabled(
          disabledTools:
              _switches.disabledTools[ClaudeSdkTools.server] ?? const {},
          serverDisabled: !_switches.serverEnabled(ClaudeSdkTools.server),
        );
      }
    }
    if (_acpSessionId != null && _process != null && effortChanged) {
      await _applyModelAndEffortToAcp(model: _model, effort: _effort);
    }
    if (_activeTurn == null &&
        _process != null &&
        (contextChanged ||
            _spawnedSkipPermissions != _shouldSkipPermissions)) {
      await _stopProcess(notifyActiveTurn: false);
    }
    if (_closed) return;
    _respondControlSuccess(requestId);
    if (skillsChanged) {
      unawaited(_emitCommandsChanged());
    }
  }

  void _handleGetContextUsage(String requestId) {
    final maxTokens = _maxContextTokens;
    if (_lastContextTokens <= 0) {
      final convId = _acpSessionId ?? _sessionId;
      if (convId != null && convId.isNotEmpty) {
        final seeded =
            AntigravityTransport.readBrainContextTokens(
              convId,
              home: _paths.home,
            )?.contextTokens ??
            _sessionLog?.readLastContextTokens();
        if (seeded != null && seeded > 0) {
          _lastContextTokens = seeded;
        }
      }
    }
    final used = _lastContextTokens;
    _respondControlSuccess(requestId, {
      'maxTokens': maxTokens,
      'rawMaxTokens': maxTokens,
      'totalTokens': used,
      'categories': AntigravityTransport.buildContextCategories(
        used,
        maxTokens,
      ),
    });
  }

  Future<void> _handleInterruptControl(String requestId) async {
    await _performInterrupt();
    _respondControlSuccess(requestId);
  }

  Future<void> _performInterrupt() async {
    _interrupted = true;
    _cancelSdkCalls();
    _cancelHookCallbacks();
    _cancelPendingPermissions(notifyAcp: true);
    _cancelPendingQuestions();

    final turn = _activeTurn;
    final sid = _acpSessionId;
    if (sid != null && sid.isNotEmpty && _process != null) {
      _sendNotification('session/cancel', {'sessionId': sid});
    }
    if (turn != null && !turn.done.isCompleted) {
      unawaited(
        turn.done.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () async {
            if (!turn.done.isCompleted && identical(_activeTurn, turn)) {
              turn.forceInterrupted();
              await _stopProcess(notifyActiveTurn: false);
            }
          },
        ),
      );
    }
  }

  void _handleCancelAsyncMessage(
    String requestId,
    Map<String, Object?> request,
  ) {
    final targetUuid = request['message_uuid'] as String?;
    var cancelled = false;
    if (targetUuid != null && targetUuid.isNotEmpty) {
      final idx = _pendingTurns.indexWhere((t) => t.uuid == targetUuid);
      if (idx >= 0) {
        _pendingTurns.removeAt(idx);
        cancelled = true;
        _emit({
          'type': 'command_lifecycle',
          'command_uuid': targetUuid,
          'state': 'cancelled',
        });
      }
    }
    _respondControlSuccess(requestId, {'cancelled': cancelled});
  }

  void _handleControlResponse(Map<String, Object?> message) {
    final response = message['response'];
    if (response is! Map) return;
    final reqId = response['request_id'] as String?;
    if (reqId == null) return;

    if (_pendingHookCallbacks.remove(reqId) case final hookCompleter?) {
      if (!hookCompleter.isCompleted) hookCompleter.complete();
      return;
    }

    if (_pendingSdkAsks.remove(reqId) case final sdkCompleter?) {
      if (!sdkCompleter.isCompleted) {
        if (response['subtype'] != 'success') {
          sdkCompleter.complete(null);
        } else {
          final payload = response['response'];
          if (payload is Map && payload['behavior'] == 'allow') {
            final updated = payload['updatedPermissions'];
            sdkCompleter.complete(
              updated is List && updated.isNotEmpty
                  ? ApprovalDecision.allowAlways
                  : ApprovalDecision.allowOnce,
            );
          } else {
            sdkCompleter.complete(ApprovalDecision.deny);
          }
        }
      }
      return;
    }

    if (_pendingPermissions.remove(reqId) case final perm?) {
      final isSuccess = response['subtype'] == 'success';
      final payload = (response['response'] as Map?)?.cast<String, Object?>();
      final allow = isSuccess && payload?['behavior'] == 'allow';
      final always =
          allow &&
          payload?['updatedPermissions'] is List &&
          (payload!['updatedPermissions'] as List).isNotEmpty;
      if (!allow) {
        _activeTurn?.markToolPermissionDenied(perm.toolCallId);
        _emit({
          'type': 'system',
          'subtype': 'permission_denied',
          'tool_use_id': perm.toolCallId,
        });
      }
      final optionId = _selectPermissionOption(
        perm.options,
        allow: allow,
        always: always,
      );
      if (optionId != null) {
        _sendJsonRpcResult(perm.rpcId, {
          'outcome': {'outcome': 'selected', 'optionId': optionId},
        });
      } else {
        _sendJsonRpcResult(perm.rpcId, {
          'outcome': {'outcome': 'cancelled'},
        });
      }
      return;
    }

    if (_pendingQuestions.remove(reqId) case final q?) {
      _handleAskQuestionControlResponse(q, response);
    }
  }

  void _handleAskQuestionControlResponse(
    _PendingAcpQuestion q,
    Map<Object?, Object?> response,
  ) {
    final turn = _activeTurn;
    final sid = _acpSessionId;
    if (turn == null || sid == null || sid.isEmpty || _closed || _interrupted) {
      return;
    }

    final isSuccess = response['subtype'] == 'success';
    final payload = (response['response'] as Map?)?.cast<String, Object?>();
    final allow = isSuccess && payload?['behavior'] == 'allow';

    String replyText;
    Map<String, String>? answersMap;
    if (allow) {
      final updatedInput =
          (payload?['updatedInput'] as Map?)?.cast<String, Object?>();
      final rawAnswers = updatedInput?['answers'];
      if (rawAnswers is Map && rawAnswers.isNotEmpty) {
        answersMap = {
          for (final entry in rawAnswers.entries)
            if (entry.key != null && entry.value != null)
              '${entry.key}': '${entry.value}',
        };
        replyText = answersMap.length == 1
            ? answersMap.values.first
            : [
                for (final e in answersMap.entries) '${e.key}: ${e.value}',
              ].join('\n');
      } else {
        replyText = 'Confirmed.';
      }
    } else {
      turn.markToolPermissionDenied(q.toolCallId);
      final denyMsg = '${payload?['message'] ?? ''}'.trim();
      replyText = denyMsg.isNotEmpty
          ? denyMsg
          : 'The user dismissed the questions without answering.';
    }

    turn.recordQuestionAnswers(q.toolCallId, answersMap);
    unawaited(turn.sendFollowUpPrompt(sid, replyText));
  }

  // --- SDK Ask & Edit Hooks ---------------------------------------------------

  Future<ApprovalDecision?> _askViaControlChannel(ApprovalRequest request) {
    if (_closed) return Future.value();
    final reqId = 'agy-ask-${++_askSeq}';
    final completer = Completer<ApprovalDecision?>();
    _pendingSdkAsks[reqId] = completer;

    final sdkTool = ClaudeSdkTools.called(request.toolName);
    final toolName = (sdkTool?.asksItself ?? false)
        ? (request.preview is CommandPreview
              ? 'Bash'
              : request.toolName.replaceFirst(
                  'mcp__${ClaudeSdkTools.server}__',
                  '',
                ))
        : request.toolName;

    final input = switch (request.preview) {
      CommandPreview(:final command, :final description) => <String, Object?>{
        'command': command,
        'description': ?description,
      },
      DiffPreview(:final path) => <String, Object?>{'file_path': path},
      TextPreview(:final text) => <String, Object?>{'text': text},
      null => const <String, Object?>{},
    };

    _emit({
      'type': 'control_request',
      'request_id': reqId,
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': toolName,
        'display_name': request.title,
        if (request.preview case CommandPreview(:final description?))
          'description': description,
        'decision_reason': ?request.reason,
        'requires_user_interaction': true,
        'input': input,
        if (request.alwaysAllowLabel case final label?)
          'permission_suggestions': [
            {
              'type': 'addRules',
              'rules': [
                {'toolName': request.toolName, 'ruleContent': label},
              ],
            },
          ],
      },
    });

    return completer.future;
  }

  void _cancelSdkCalls() {
    if (!_sdkTurnCancelled.isCompleted) {
      _sdkTurnCancelled.complete();
    }
    _sdkTurnCancelled = Completer<void>();
    if (_pendingSdkAsks.isNotEmpty) {
      for (final MapEntry(key: reqId, value: completer)
          in [..._pendingSdkAsks.entries]) {
        _pendingSdkAsks.remove(reqId);
        if (!completer.isCompleted) {
          completer.complete(null);
        }
        _emit({'type': 'control_cancel_request', 'request_id': reqId});
      }
    }
  }

  void _cancelHookCallbacks() {
    _activeTurn?.cancelHooks();
    if (_pendingHookCallbacks.isEmpty) return;
    for (final MapEntry(key: reqId, value: completer)
        in [..._pendingHookCallbacks.entries]) {
      _pendingHookCallbacks.remove(reqId);
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
  }

  void _parseInitializeHooks(Object? rawHooks) {
    _registeredHooks.clear();
    if (rawHooks is! Map) return;
    for (final MapEntry(:key, :value) in rawHooks.entries) {
      if (key is! String || key.isEmpty || value is! List) continue;
      final rules = <({RegExp? matcher, List<String> callbackIds})>[];
      for (final rawRule in value) {
        if (rawRule is! Map) continue;
        final rawIds = rawRule['hookCallbackIds'];
        if (rawIds is! List) continue;
        final callbackIds = [
          for (final id in rawIds)
            if (id is String && id.isNotEmpty) id,
        ];
        if (callbackIds.isEmpty) continue;
        RegExp? regex;
        if (rawRule['matcher'] case final String pattern
            when pattern.trim().isNotEmpty) {
          try {
            regex = RegExp('^(?:$pattern)\$');
          } on FormatException {
            regex = null;
          }
        }
        rules.add((matcher: regex, callbackIds: callbackIds));
      }
      if (rules.isNotEmpty) {
        _registeredHooks[key] = rules;
      }
    }
  }

  List<String> _matchingHookCallbackIds(String hookEvent, String toolName) {
    final rules = _registeredHooks[hookEvent];
    if (rules == null || rules.isEmpty) return const [];
    final ids = <String>[];
    for (final rule in rules) {
      if (rule.matcher == null || rule.matcher!.hasMatch(toolName)) {
        ids.addAll(rule.callbackIds);
      }
    }
    return ids;
  }

  Future<void> _dispatchEditHooks(
    String hookEvent, {
    required String toolName,
    required Map<String, Object?> toolInput,
    String? toolUseId,
    bool Function()? isCancelled,
  }) async {
    if (_closed || _interrupted || (isCancelled?.call() ?? false)) return;
    final callbackIds = _matchingHookCallbackIds(hookEvent, toolName);
    if (callbackIds.isEmpty) return;
    for (final callbackId in callbackIds) {
      if (_closed || _interrupted || (isCancelled?.call() ?? false)) return;
      final reqId = 'agy-hook-${++_hookSeq}';
      final completer = Completer<void>();
      _pendingHookCallbacks[reqId] = completer;
      _emit({
        'type': 'control_request',
        'request_id': reqId,
        'request': {
          'subtype': 'hook_callback',
          'callback_id': callbackId,
          'input': {
            'hook_event_name': hookEvent,
            'tool_name': toolName,
            'tool_input': toolInput,
            'tool_use_id': ?toolUseId,
          },
        },
      });
      await completer.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () {
          _pendingHookCallbacks.remove(reqId);
        },
      );
      if (_closed || _interrupted || (isCancelled?.call() ?? false)) return;
    }
  }

  // --- Commands, Usage, File Suggestions, MCP & Hooks listing -----------------

  Future<List<Map<String, Object?>>> _loadCommands() async {
    List<Map<String, Object?>> discovered;
    try {
      discovered = await discoverAntigravityCommands(
        cwd: launch.cwd,
        home: _paths.home,
        disabledSkills: _disabledSkills,
      );
    } on Object {
      discovered = antigravityBuiltinCommands;
    }
    final live = _acpSlashCommands;
    if (live == null || live.isEmpty) return discovered;
    final seen = <String>{
      for (final c in discovered)
        if (c['name'] is String) (c['name'] as String).toLowerCase(),
    };
    return [
      ...discovered,
      for (final c in live)
        if (seen.add('${c['name']}'.toLowerCase())) c,
    ];
  }

  Future<void> _emitCommandsChanged() async {
    final commands = await _loadCommands();
    if (_closed) return;
    _emit({
      'type': 'system',
      'subtype': 'commands_changed',
      'commands': commands,
    });
  }

  Future<void> _handleGetUsage(String requestId) async {
    final scopedHome = _paths.home;
    AntigravityAccount? account;
    AntigravityAccounts? tempAccounts;
    try {
      await AntigravityAccounts.instance.ensureInitialized();
      final instanceDir = AntigravityAccounts.instance.dataDirectoryPath;
      final expectedDir = scopedHome.isNotEmpty
          ? p.join(scopedHome, '.ayte', 'antigravity_accounts')
          : '';
      if (expectedDir.isNotEmpty && !p.equals(instanceDir, expectedDir)) {
        tempAccounts = AntigravityAccounts(dataDir: expectedDir);
        await tempAccounts.ensureInitialized();
        account = tempAccounts.currentAccount;
      } else {
        account = AntigravityAccounts.instance.currentAccount;
      }
    } on Object {
      account = AntigravityAccounts.instance.currentAccount;
    } finally {
      tempAccounts?.dispose();
    }
    if (_closed) return;
    _respondControlSuccess(requestId, _buildUsagePayload(account));
  }

  static Map<String, Object?> _buildUsagePayload(AntigravityAccount? account) {
    final quota = account?.quota;
    if (account == null || quota == null) {
      return const {'rate_limits_available': false};
    }
    final groups = quota.resolvedUsageGroups;
    final windows = <Map<String, Object?>>[
      for (final g in groups)
        for (final b in g.buckets)
          {
            'label': (g.displayName.isNotEmpty && b.window.isNotEmpty)
                ? '${g.displayName} (${b.window})'
                : (b.displayName.isNotEmpty
                      ? b.displayName
                      : (b.bucketId.isNotEmpty ? b.bucketId : g.displayName)),
            'utilization': ((1.0 - b.remainingFraction.clamp(0.0, 1.0)) * 100.0)
                .clamp(0.0, 100.0),
            'remaining_fraction': b.remainingFraction.clamp(0.0, 1.0),
            if (b.resetAt case final dt?)
              'resets_at': dt.toUtc().toIso8601String(),
          },
    ];
    if (windows.isEmpty) {
      return const {'rate_limits_available': false};
    }
    final tierBadge = quota.tier == AntigravityTier.unknown
        ? 'Antigravity'
        : 'Antigravity ${quota.tier.badge}';
    return {
      'rate_limits_available': true,
      'subscription_type': tierBadge,
      'rate_limits': {'windows': windows},
    };
  }

  Future<List<String>> _getWorkspaceFileIndex({bool forceRefresh = false}) async {
    final now = _now();
    final cached = _fileIndexCache;
    if (!forceRefresh &&
        cached != null &&
        now.difference(cached.cachedAt) < const Duration(seconds: 4)) {
      return cached.entries;
    }
    if (!forceRefresh && _fileIndexInFlight != null) {
      return _fileIndexInFlight!;
    }
    final cwd = launch.cwd;
    final future = Isolate.run<List<String>>(() {
      if (cwd.isEmpty || !Directory(cwd).existsSync()) {
        return const <String>[];
      }
      final dirs = <String>{};
      final files = <String>[];
      for (final entry in walkUnignored(
        cwd,
        skipDirectory: (_, name) => ideIndexExcludedDirectories.contains(name),
      )) {
        final rel = entry.relative;
        files.add(rel);
        var slash = rel.indexOf('/');
        while (slash > 0) {
          dirs.add(rel.substring(0, slash + 1));
          slash = rel.indexOf('/', slash + 1);
        }
        if (files.length >= 10000) break;
      }
      final sortedDirs = dirs.toList()..sort();
      return <String>[...sortedDirs, ...files];
    });
    _fileIndexInFlight = future;
    try {
      final entries = await future;
      _fileIndexCache = (cachedAt: _now(), entries: entries);
      return entries;
    } on Object {
      return cached?.entries ?? const <String>[];
    } finally {
      if (identical(_fileIndexInFlight, future)) {
        _fileIndexInFlight = null;
      }
    }
  }

  Future<void> _handleFileSuggestions(
    String requestId,
    Map<String, Object?> request,
  ) async {
    final query = (request['query'] as String? ?? '').trim();
    final limit = (request['limit'] as num?)?.toInt().clamp(1, 200) ?? 50;
    final cachedAge = _fileIndexCache == null
        ? null
        : _now().difference(_fileIndexCache!.cachedAt);
    var entries = await _getWorkspaceFileIndex();
    if (_closed) return;
    if (query.isNotEmpty &&
        cachedAge != null &&
        cachedAge > const Duration(milliseconds: 250)) {
      final hasAny = _rankFileSuggestions(entries, query, limit: 1).isNotEmpty;
      if (!hasAny) {
        entries = await _getWorkspaceFileIndex(forceRefresh: true);
        if (_closed) return;
      }
    }
    final matches = _rankFileSuggestions(entries, query, limit: limit);
    _respondControlSuccess(requestId, {
      'suggestions': [
        for (final path in matches) {'path': path},
      ],
      'cwd': launch.cwd,
    });
  }

  static List<String> _rankFileSuggestions(
    List<String> entries,
    String query, {
    int limit = 50,
  }) {
    if (entries.isEmpty) return const [];
    final normQuery = query.replaceAll('\\', '/').trim();
    if (normQuery.isEmpty) {
      final files = [for (final e in entries) if (!e.endsWith('/')) e];
      if (files.length >= limit) return files.take(limit).toList();
      final dirs = [for (final e in entries) if (e.endsWith('/')) e];
      return [...files, ...dirs].take(limit).toList();
    }
    final qLower = normQuery.toLowerCase();
    final scored = <({String path, int score})>[];
    for (final path in entries) {
      final match = ideFuzzyMatch(normQuery, path);
      if (match == null) continue;
      final trimmed =
          path.endsWith('/') ? path.substring(0, path.length - 1) : path;
      final base = p.posix.basename(trimmed).toLowerCase();
      var score = match.score;
      if (base == qLower) {
        score += 40;
      } else if (base.startsWith(qLower)) {
        score += 25;
      } else if (base.contains(qLower)) {
        score += 15;
      } else if (path.toLowerCase().contains(qLower)) {
        score += 8;
      }
      if (path.endsWith('/')) score -= 2;
      scored.add((path: path, score: score));
    }
    scored.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      if (cmp != 0) return cmp;
      final lenCmp = a.path.length.compareTo(b.path.length);
      if (lenCmp != 0) return lenCmp;
      return a.path.compareTo(b.path);
    });
    return [for (final item in scored.take(limit)) item.path];
  }

  bool _isMcpServerEnabled(Customization item) {
    if (item.enabled == false) return false;
    final norm = ExtensionSwitches.normalize(item.name);
    return _switches.serverEnabled(item.name) && _switches.serverEnabled(norm);
  }

  Future<Map<String, Customization>> _loadExternalMcpServers() async {
    final home = _paths.home;
    final store = home.isNotEmpty
        ? CustomizationStore(
            configDir: p.join(home, '.gemini', 'config'),
            homeDir: home,
          )
        : CustomizationStore();
    final listed = await store.list(
      CustomizationKind.mcps,
      project: launch.cwd.isNotEmpty ? launch.cwd : null,
    );
    return {
      for (final item in listed)
        if (item.name.isNotEmpty) item.name: item,
    };
  }

  static String _mcpStatusString(McpProbeStatus status) => switch (status) {
    McpProbeStatus.connected => 'connected',
    McpProbeStatus.needsAuth => 'needs-auth',
    McpProbeStatus.disabled => 'disabled',
    McpProbeStatus.checking => 'pending',
    McpProbeStatus.failed => 'failed',
  };

  Future<McpProbeResult> _probeExternalServer(
    Customization item, {
    bool forceRefresh = false,
  }) async {
    if (!_isMcpServerEnabled(item)) {
      return McpProbeResult.disabled;
    }
    if (!forceRefresh) {
      final cached = _mcpProbeCache[item.name];
      if (cached != null && cached.status != McpProbeStatus.disabled) {
        return cached;
      }
    }
    final cfg = item.server;
    if (cfg == null) {
      return const McpProbeResult(
        McpProbeStatus.failed,
        message: 'Invalid MCP server configuration.',
      );
    }
    final result = await probeMcpServer(
      cfg,
      cwd: launch.cwd.isNotEmpty ? launch.cwd : null,
      timeout: const Duration(seconds: 3),
    );
    _mcpProbeCache[item.name] = result;
    return result;
  }

  Future<void> _handleMcpStatus(String requestId) async {
    final servers = <Map<String, Object?>>[];
    if (launch.sdkServers.contains(ClaudeSdkTools.server)) {
      final sdkEnabled = _switches.serverEnabled(ClaudeSdkTools.server);
      final rpc = await ClaudeSdkTools.handle(
        const {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
        ClaudeSdkCall(cwd: launch.cwd),
      );
      final rawTools = switch (rpc['result']) {
        {'tools': final List list} => list,
        _ => const <Object?>[],
      };
      servers.add({
        'name': ClaudeSdkTools.server,
        'status': sdkEnabled ? 'connected' : 'disabled',
        'scope': 'sdk',
        'serverInfo': const {
          'name': ClaudeSdkTools.server,
          'version': '1.0.0',
        },
        'tools': [
          for (final tool in rawTools)
            if (tool is Map && tool['name'] is String)
              if (_switches.toolEnabled(
                    ClaudeSdkTools.server,
                    tool['name'] as String,
                  ) &&
                  _switches.toolEnabled(
                    ClaudeSdkTools.server,
                    ExtensionSwitches.normalize(tool['name'] as String),
                  ))
                {'name': tool['name']},
        ],
      });
    }
    final external = await _loadExternalMcpServers();
    if (_closed) return;
    final probed = await Future.wait([
      for (final item in external.values)
        _probeExternalServer(item).then((res) => (item: item, result: res)),
    ]);
    if (_closed) return;
    for (final (:item, :result) in probed) {
      final disabled = !_isMcpServerEnabled(item);
      final effective = disabled ? McpProbeResult.disabled : result;
      servers.add({
        'name': item.name,
        'status': _mcpStatusString(effective.status),
        'scope': item.scope.name,
        if (effective.message case final msg? when msg.trim().isNotEmpty)
          'error': msg.trim(),
        if (effective.server case final info? when info.trim().isNotEmpty)
          'serverInfo': {'name': item.name, 'version': info.trim()},
        if (effective.tools case final tools?)
          'tools': [
            for (final tool in tools) {'name': tool.name},
          ],
      });
    }
    _respondControlSuccess(requestId, {'mcpServers': servers});
  }

  Future<void> _handleMcpToggle(
    String requestId,
    Map<String, Object?> request,
  ) async {
    final name = (request['serverName'] as String? ?? '').trim();
    final enabled = request['enabled'] == true;
    if (name.isNotEmpty) {
      _switches = _switches.withServer(name, enabled);
      final norm = ExtensionSwitches.normalize(name);
      if (norm != name) {
        _switches = _switches.withServer(norm, enabled);
      }
      if (ExtensionSwitches.save case final save?) {
        unawaited(
          Future<void>.sync(() => save(_switches)).catchError((Object _) {}),
        );
      }
      if (name == ClaudeSdkTools.server) {
        _sdkBridge?.updateDisabled(
          disabledTools:
              _switches.disabledTools[ClaudeSdkTools.server] ?? const {},
          serverDisabled: !enabled,
        );
      } else if (!enabled) {
        _mcpProbeCache[name] = McpProbeResult.disabled;
      } else {
        _mcpProbeCache.remove(name);
      }
      if (_activeTurn == null && _process != null) {
        await _stopProcess(notifyActiveTurn: false);
        if (_closed) return;
      }
    }
    _respondControlSuccess(requestId);
  }

  Future<void> _handleMcpReconnect(
    String requestId,
    Map<String, Object?> request,
  ) async {
    final name = (request['serverName'] as String? ?? '').trim();
    if (name == ClaudeSdkTools.server) {
      await _ensureBridge();
    } else if (name.isNotEmpty) {
      _mcpProbeCache.remove(name);
      final external = await _loadExternalMcpServers();
      if (_closed) return;
      if (external[name] case final item?) {
        await _probeExternalServer(item, forceRefresh: true);
      }
    }
    _respondControlSuccess(requestId);
  }

  Future<void> _handleMcpAuthenticate(
    String requestId,
    Map<String, Object?> request,
  ) async {
    final name = (request['serverName'] as String? ?? '').trim();
    if (name.isNotEmpty && name != ClaudeSdkTools.server) {
      _mcpProbeCache.remove(name);
      final external = await _loadExternalMcpServers();
      if (_closed) return;
      if (external[name] case final item?) {
        await _probeExternalServer(item, forceRefresh: true);
      }
    }
    _respondControlSuccess(requestId);
  }

  Future<void> _handleGetHooksListing(String requestId) async {
    final home = _paths.home;
    final cwd = launch.cwd;
    final sources = <(String source, String path)>[
      if (home.isNotEmpty)
        ('user', p.join(home, '.gemini', 'config', 'hooks.json')),
      if (cwd.isNotEmpty) ...[
        ('project', p.join(cwd, '.agents', 'hooks.json')),
        ('local', p.join(cwd, '.agents', 'hooks.local.json')),
      ],
    ];
    final hooks = <Map<String, Object?>>[];
    for (final (source, path) in sources) {
      final file = File(path);
      if (!file.existsSync()) continue;
      try {
        final raw = const Utf8Decoder(
          allowMalformed: true,
        ).convert(await file.readAsBytes());
        final decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        final events = decoded['hooks'];
        if (events is! Map) continue;
        for (final MapEntry(:key, :value) in events.entries) {
          if (key is! String || value is! List) continue;
          for (final group in value) {
            if (group is! Map) continue;
            final matcher = '${group['matcher'] ?? ''}';
            final groupHooks = group['hooks'];
            if (groupHooks is! List) continue;
            for (final hook in groupHooks) {
              if (hook is! Map) continue;
              hooks.add({
                'event': key,
                'matcher': matcher,
                'source': source,
                'type': '${hook['type'] ?? 'command'}',
                'commandText': '${hook['command'] ?? hook['prompt'] ?? ''}',
              });
            }
          }
        }
      } on Object {
        // Skip unreadable or malformed hooks file.
      }
    }
    if (_closed) return;
    _respondControlSuccess(requestId, {'hooks': hooks});
  }

  static ExtensionSwitches _switchesFromDenyRules(
    List<String> deny, {
    required ExtensionSwitches previous,
  }) {
    final disabledServers = <String>{};
    final disabledTools = <String, Set<String>>{};
    final prevServersByNorm = <String, String>{
      for (final s in previous.disabledTools.keys)
        ExtensionSwitches.normalize(s): s,
      for (final s in previous.disabledServers)
        ExtensionSwitches.normalize(s): s,
    };
    final prevToolsByServer = <String, Map<String, List<String>>>{};
    for (final MapEntry(key: server, value: tools)
        in previous.disabledTools.entries) {
      final byNorm = <String, List<String>>{};
      for (final tool in tools) {
        (byNorm[ExtensionSwitches.normalize(tool)] ??= <String>[]).add(tool);
      }
      prevToolsByServer[server] = byNorm;
    }
    for (final rule in deny) {
      if (!rule.startsWith('mcp__')) continue;
      final rest = rule.substring(5);
      if (rest.isEmpty) continue;
      final sep = rest.indexOf('__');
      if (sep < 0) {
        disabledServers.add(prevServersByNorm[rest] ?? rest);
      } else {
        final serverKey = rest.substring(0, sep);
        final server = prevServersByNorm[serverKey] ?? serverKey;
        final normTool = rest.substring(sep + 2);
        if (server.isNotEmpty && normTool.isNotEmpty) {
          final target = disabledTools[server] ??= <String>{};
          final originals = prevToolsByServer[server]?[normTool];
          if (originals != null && originals.isNotEmpty) {
            target.addAll(originals);
          } else {
            target.add(normTool);
          }
        }
      }
    }
    return ExtensionSwitches(
      disabledServers: disabledServers,
      disabledTools: disabledTools,
      disabledSkills: previous.disabledSkills,
    );
  }

  // --- Turn Queue & Prompt Execution ------------------------------------------

  Future<void> _drainTurnQueue() async {
    if (_drainingTurns) return;
    _drainingTurns = true;
    try {
      while (!_closed && _pendingTurns.isNotEmpty) {
        final next = _pendingTurns.removeAt(0);
        _activeTurnUuid = next.uuid;
        try {
          await _runUserTurn(next.message);
        } on Object {
          // _runUserTurn emits error results directly.
        } finally {
          _activeTurnUuid = null;
        }
      }
    } finally {
      _drainingTurns = false;
    }
  }

  Future<({List<Map<String, Object?>> blocks, String plainText})>
  _extractPromptBlocks(Map<String, Object?> userMessage) async {
    final msg = userMessage['message'];
    if (msg is! Map) return (blocks: const <Map<String, Object?>>[], plainText: '');
    final content = msg['content'];
    if (content is String) {
      return (
        blocks: [
          if (content.trim().isNotEmpty) {'type': 'text', 'text': content},
        ],
        plainText: content,
      );
    }
    if (content is! List) {
      return (blocks: const <Map<String, Object?>>[], plainText: '');
    }

    final blocks = <Map<String, Object?>>[];
    final textParts = <String>[];
    var imageIndex = 0;

    for (final raw in content) {
      if (raw is! Map) continue;
      switch (raw['type']) {
        case 'text':
          final text = '${raw['text'] ?? ''}';
          if (text.trim().isNotEmpty) {
            blocks.add({'type': 'text', 'text': text});
            textParts.add(text.trim());
          }
        case 'image':
          final source = raw['source'];
          if (source is Map && source['type'] == 'base64') {
            final data = source['data'] as String?;
            final mediaType = source['media_type'] as String? ?? 'image/png';
            if (data != null && data.isNotEmpty) {
              if (_supportsImagePrompt) {
                blocks.add({
                  'type': 'image',
                  'data': data,
                  'mimeType': mediaType,
                });
              } else {
                final savedPath = await _saveTempImage(data, mediaType);
                if (_closed) {
                  return (
                    blocks: const <Map<String, Object?>>[],
                    plainText: '',
                  );
                }
                if (savedPath != null) {
                  imageIndex++;
                  final note =
                      '[Attached image #$imageIndex saved at $savedPath — use read_file to inspect it]';
                  blocks.add({'type': 'text', 'text': note});
                  textParts.add(note);
                }
              }
            }
          }
      }
    }
    return (blocks: blocks, plainText: textParts.join('\n\n'));
  }

  Future<String?> _saveTempImage(String base64Data, String mediaType) async {
    final op = Completer<void>();
    _inFlightImageWrites.add(op.future);
    try {
      final bytes = base64Decode(base64Data);
      if (_closed) return null;
      final ext = mediaType.contains('jpeg') || mediaType.contains('jpg')
          ? 'jpg'
          : mediaType.contains('webp')
          ? 'webp'
          : 'png';
      var imgDir = _tempImageDir;
      if (imgDir == null) {
        final dir = Directory(
          p.join(
            DataDirectory.current.cacheDir,
            'agy-img',
            '$pid-${++_imgDirSeq}',
          ),
        );
        _tempImageDirs[dir.path] = dir;
        await dir.create(recursive: true);
        if (_closed) {
          await _deleteTempDirWithRetry(dir);
          return null;
        }
        imgDir = _tempImageDir = dir;
      }
      final tempFile = File(p.join(imgDir.path, 'img_${++_imgSeq}.$ext'));
      await tempFile.writeAsBytes(bytes);
      if (_closed) {
        await _deleteTempDirWithRetry(imgDir);
        return null;
      }
      return tempFile.path;
    } on Object {
      if (_closed) {
        await _cleanupTempImages();
      }
      return null;
    } finally {
      if (!op.isCompleted) op.complete();
      _inFlightImageWrites.remove(op.future);
    }
  }

  Future<void> _runUserTurn(Map<String, Object?> userMessage) async {
    if (_closed) return;
    final extracted = await _extractPromptBlocks(userMessage);
    if (_closed || extracted.blocks.isEmpty) return;

    final plainTrimmed = extracted.plainText.trim();
    if (userMessage['uuid'] case final String commandUuid
        when commandUuid.isNotEmpty) {
      _emit({
        'type': 'command_lifecycle',
        'command_uuid': commandUuid,
        'state': 'started',
      });
    }

    if (plainTrimmed == '/clear') {
      _cancelSdkCalls();
      _cancelHookCallbacks();
      _cancelPendingPermissions(notifyAcp: true);
      _cancelPendingQuestions();
      await _stopProcess(notifyActiveTurn: false);
      _acpSessionId = null;
      _sessionId = null;
      _sessionLog = null;
      _pendingCustomTitle = null;
      _needsHistorySeed = false;
      _hasForeignSessionOnly = false;
      _initEmitted = false;
      _activeTurn = null;
      _lastContextTokens = 0;
      _fileIndexCache = null;
      await _cleanupTempImages();
      _sdkBridge?.updateSessionId(null);
      _emit({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'result': '',
        'duration_ms': 0,
      });
      _emit({
        'type': 'system',
        'subtype': 'session_state_changed',
        'state': 'idle',
      });
      return;
    }

    final turnStartedAt = _now();
    _interrupted = false;

    try {
      await _ensureSession();
    } on Object catch (error) {
      if (_closed) return;
      _emit({
        'type': 'result',
        'subtype': 'error',
        'is_error': true,
        'result': '$error',
        'duration_ms': _elapsedTurnMs(turnStartedAt),
      });
      _emit({
        'type': 'system',
        'subtype': 'session_state_changed',
        'state': 'idle',
      });
      return;
    }
    if (_closed) return;

    var promptBlocks = extracted.blocks;
    final startedFreshWithSeed = _needsHistorySeed;
    if (_needsHistorySeed && _sessionLog != null) {
      _needsHistorySeed = false;
      final priorSummary = _sessionLog!.buildRecentContextSummary();
      if (priorSummary.isNotEmpty) {
        promptBlocks = [
          {
            'type': 'text',
            'text':
                '<CONVERSATION_CONTEXT>\n'
                'Previous turns in this session before switching to Antigravity CLI:\n'
                '$priorSummary\n'
                '</CONVERSATION_CONTEXT>',
          },
          ...promptBlocks,
        ];
      }
    }

    final isManualCompact =
        plainTrimmed == '/compact' || plainTrimmed.startsWith('/compact ');
    final turnKey = _nextTurnKey();
    final preTurnContextTokens = _lastContextTokens;
    final peakContextTokens = startedFreshWithSeed ? 0 : preTurnContextTokens;

    final userRecord = <String, Object?>{
      'type': 'user',
      'message': userMessage['message'],
      'timestamp': turnStartedAt.toUtc().toIso8601String(),
      if (userMessage['uuid'] case final String id when id.isNotEmpty)
        'uuid': id,
    };
    _sessionLog?.append(userRecord);

    _emit({
      'type': 'system',
      'subtype': 'session_state_changed',
      'state': 'working',
    });

    final turn = _AcpActiveTurn(
      transport: this,
      turnKey: turnKey,
      startedAt: turnStartedAt,
      isManualCompact: isManualCompact,
      startedFreshWithSeed: startedFreshWithSeed,
      initialPeakContextTokens: peakContextTokens,
    );
    _activeTurn = turn;

    try {
      await turn.runPrompt(_acpSessionId!, promptBlocks);
      if (_closed) return;

      if (turn.hitQuotaLimit && !_interrupted && !_closed) {
        final switched = await AntigravityAccounts.instance.tryAutoFailover(
          modelId: _model,
        );
        if (_closed) return;
        if (switched != null) {
          await _stopProcess(notifyActiveTurn: false);
          if (_closed) return;
          final failoverKey = _nextTurnKey();
          _emit({
            'type': 'assistant',
            'uuid': 'agy-failover-$failoverKey',
            'message': {
              'id': 'agy-failover-$failoverKey',
              'model': _model,
              'role': 'assistant',
              'content': [
                {
                  'type': 'text',
                  'text':
                      '> ⚡ 当前账号触发配额上限，已自动切换至备用账号 **${switched.email}** 继续执行。\n',
                },
              ],
            },
          });
          await _ensureSession();
          if (_closed) return;
          final failoverTurn = _AcpActiveTurn(
            transport: this,
            turnKey: failoverKey,
            startedAt: turnStartedAt,
            isManualCompact: isManualCompact,
            startedFreshWithSeed: startedFreshWithSeed,
            initialPeakContextTokens: peakContextTokens,
            allowAutoFailover: false,
          );
          _activeTurn = failoverTurn;
          await failoverTurn.runPrompt(_acpSessionId!, promptBlocks);
          if (_closed) return;
        } else {
          _emit({
            'type': 'result',
            'subtype': 'error',
            'is_error': true,
            'result': turn.deferredQuotaError ?? 'Antigravity CLI 配额已达上限',
            'duration_ms': _elapsedTurnMs(turnStartedAt),
          });
        }
      }
    } on Object catch (error) {
      if (_closed) return;
      _emit({
        'type': 'result',
        'subtype': 'error',
        'is_error': true,
        'result': 'Antigravity ACP 执行失败：$error',
        'duration_ms': _elapsedTurnMs(turnStartedAt),
      });
    } finally {
      _activeTurn = null;
      _activeTurnUuid = null;
      _cancelSdkCalls();
      _cancelPendingPermissions(notifyAcp: true);
      _cancelPendingQuestions();
    }

    if (_closed) return;
    AntigravityAccounts.instance.scheduleActiveQuotaRefresh();
    _emit({
      'type': 'system',
      'subtype': 'session_state_changed',
      'state': 'idle',
    });
  }

  // --- Process termination & cleanup ------------------------------------------

  Future<void> _stopProcess({bool notifyActiveTurn = false}) {
    final proc = _process;
    _process = null;
    _sessionInitFuture = null;
    if (proc != null) KernelRuntime.instance.notifyChanged();
    final outSub = _stdoutSub;
    final errSub = _stderrSub;
    _stdoutSub = null;
    _stderrSub = null;
    final targetTurn = notifyActiveTurn ? _activeTurn : null;
    _failAllPendingRpc('Antigravity ACP 已停止');
    if (proc == null && outSub == null && errSub == null) {
      targetTurn?.handleProcessExit(-1, _stderrSummary);
      return Future.value();
    }
    final future = _trackCleanup(
      _runStopProcess(
        proc: proc,
        outSub: outSub,
        errSub: errSub,
        targetTurn: targetTurn,
      ),
    );
    _pendingStops.add(future);
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        _pendingStops.remove(future);
      }),
    );
    return future;
  }

  Future<void> _runStopProcess({
    required Process? proc,
    required StreamSubscription<String>? outSub,
    required StreamSubscription<String>? errSub,
    required _AcpActiveTurn? targetTurn,
  }) async {
    if (proc != null) {
      await _terminateProcessTree(proc);
      await _awaitProcessExitBounded(proc);
    }
    await outSub?.cancel();
    await errSub?.cancel();
    targetTurn?.handleProcessExit(-1, _stderrSummary);
  }

  Future<void> _terminateProcessTree(Process proc) async {
    if (Platform.isWindows) {
      try {
        await Process.run('taskkill', ['/pid', '${proc.pid}', '/T', '/F']);
      } on Object {
        try {
          proc.kill();
        } on Object {
          // Ignore if already exited.
        }
      }
      try {
        unawaited(proc.stdin.close().catchError((Object _) {}));
      } on Object {
        // Ignore.
      }
    } else {
      try {
        unawaited(proc.stdin.close().catchError((Object _) {}));
      } on Object {
        // Ignore.
      }
      final descendants = await _posixDescendantPids(proc.pid);
      try {
        proc.kill(ProcessSignal.sigterm);
      } on Object {
        // Ignore if already exited.
      }
      for (final childPid in descendants.reversed) {
        try {
          Process.killPid(childPid, ProcessSignal.sigterm);
        } on Object {
          // Ignore if already exited.
        }
      }
      if (descendants.isNotEmpty) {
        await _waitForPosixPidsToExit(descendants);
      }
    }
  }

  static Future<List<int>> _posixDescendantPids(int rootPid) async {
    final result = <int>[];
    final visited = <int>{rootPid};
    final queue = <int>[rootPid];
    while (queue.isNotEmpty) {
      final parent = queue.removeAt(0);
      try {
        final res = await Process.run('pgrep', ['-P', '$parent']);
        if (res.exitCode != 0) continue;
        for (final line in '${res.stdout}'.split(RegExp(r'\s+'))) {
          final childPid = int.tryParse(line.trim());
          if (childPid != null && childPid > 0 && visited.add(childPid)) {
            result.add(childPid);
            queue.add(childPid);
          }
        }
      } on Object {
        break;
      }
    }
    return result;
  }

  static Future<void> _waitForPosixPidsToExit(List<int> pids) async {
    final alive = pids.toList();
    bool checkAlive(int targetPid) {
      try {
        return Process.killPid(targetPid, ProcessSignal.sigcont);
      } on Object {
        return false;
      }
    }

    final graceDeadline = DateTime.now().add(const Duration(milliseconds: 300));
    while (alive.isNotEmpty && DateTime.now().isBefore(graceDeadline)) {
      alive.removeWhere((p) => !checkAlive(p));
      if (alive.isEmpty) return;
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    for (final targetPid in alive.reversed) {
      try {
        Process.killPid(targetPid, ProcessSignal.sigkill);
      } on Object {
        // Ignore if already exited.
      }
    }
    final killDeadline = DateTime.now().add(const Duration(milliseconds: 200));
    while (alive.isNotEmpty && DateTime.now().isBefore(killDeadline)) {
      alive.removeWhere((p) => !checkAlive(p));
      if (alive.isEmpty) return;
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
  }

  Future<void> _awaitProcessExitBounded(
    Process proc, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    try {
      await proc.exitCode.timeout(
        timeout,
        onTimeout: () {
          try {
            proc.kill(ProcessSignal.sigkill);
          } on Object {
            // Ignore.
          }
          return -1;
        },
      );
    } on Object {
      // Ignore if exitCode fails.
    }
  }

  Future<bool> _deleteDirWithRetry(Directory dir) async {
    for (var attempt = 0; attempt < 20; attempt++) {
      try {
        if (!dir.existsSync()) return true;
        dir.deleteSync(recursive: true);
        return true;
      } on FileSystemException {
        if (attempt == 19) return false;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      } on Object {
        return false;
      }
    }
    return !dir.existsSync();
  }

  Future<void> _deleteTempDirWithRetry(Directory dir) async {
    if (await _deleteDirWithRetry(dir)) {
      _tempImageDirs.remove(dir.path);
    }
  }

  void _cleanupTempImagesSync() {
    _tempImageDir = null;
    for (final dir in [..._tempImageDirs.values]) {
      try {
        if (!dir.existsSync()) {
          _tempImageDirs.remove(dir.path);
        } else {
          dir.deleteSync(recursive: true);
          _tempImageDirs.remove(dir.path);
        }
      } on Object {
        // Retry asynchronously on close.
      }
    }
  }

  Future<void> _cleanupTempImages() async {
    _tempImageDir = null;
    final dirs = [..._tempImageDirs.values];
    if (dirs.isEmpty) return;
    await Future.wait([for (final dir in dirs) _deleteTempDirWithRetry(dir)]);
  }

  Future<void> _cleanupBridgeOnClose() async {
    final bridge = _sdkBridge;
    _sdkBridge = null;
    if (bridge != null) {
      try {
        await bridge.close(force: true);
      } on Object {
        // Best-effort bridge close.
      }
    }
  }

  Future<void> _finalizeClose() async {
    try {
      while (true) {
        final pending = <Future<void>>[
          ..._inFlightSpawns,
          ..._pendingCleanups,
          ..._inFlightImageWrites,
        ];
        if (pending.isEmpty) break;
        for (final f in pending) {
          try {
            await f;
          } on Object {
            // Drain best-effort.
          }
        }
      }
      await _cleanupBridgeOnClose();
      await _cleanupTempImages();
    } finally {
      _live.remove(this);
      KernelRuntime.instance.notifyChanged();
      if (!_messages.isClosed) {
        final exitCode = _lastExitCode ?? 0;
        final errText = _stderrSummary;
        if (!_messages.hasListener) {
          _deferredMessages.clear();
        }
        _messages
          ..add(ClaudeExit.message(exitCode, errText, executable: executable))
          ..close();
      }
      if (!_exited.isCompleted) {
        _exited.complete();
      }
    }
  }

  @override
  void close() {
    if (_closed) return;
    if (_acpSessionId case final sid? when sid.isNotEmpty && _process != null) {
      if (_activeTurn != null) {
        _sendNotification('session/cancel', {'sessionId': sid});
      }
      _sendNotification('session/close', {'sessionId': sid});
    }
    _closed = true;
    _interrupted = true;
    _pendingTurns.clear();
    _cancelSdkCalls();
    _cancelHookCallbacks();
    _cancelPendingPermissions(notifyAcp: false);
    _cancelPendingQuestions();
    _failAllPendingRpc('Antigravity ACP 已关闭');
    _cleanupTempImagesSync();

    if (_sdkBridge != null) {
      unawaited(_trackCleanup(_cleanupBridgeOnClose()));
    }

    final hasProcessWork =
        _process != null || _stdoutSub != null || _stderrSub != null;
    if (hasProcessWork) {
      unawaited(_stopProcess(notifyActiveTurn: true));
    } else {
      _activeTurn?.handleProcessExit(_lastExitCode ?? 0, _stderrSummary);
    }

    final hasPendingWork =
        hasProcessWork ||
        _sdkBridge != null ||
        _inFlightSpawns.isNotEmpty ||
        _pendingCleanups.isNotEmpty ||
        _inFlightImageWrites.isNotEmpty ||
        _tempImageDirs.isNotEmpty;

    if (!hasPendingWork) {
      _live.remove(this);
      KernelRuntime.instance.notifyChanged();
      if (!_messages.isClosed) {
        if (!_messages.hasListener) {
          _deferredMessages.clear();
        }
        _messages
          ..add(
            ClaudeExit.message(
              _lastExitCode ?? 0,
              _stderrSummary,
              executable: executable,
            ),
          )
          ..close();
      }
      if (!_exited.isCompleted) {
        _exited.complete();
      }
      return;
    }

    _closeCleanupFuture ??= _finalizeClose();
  }

  // --- ACP Tool & Usage Mapping Helpers ---------------------------------------

  static String _resolveAcpToolName(Map<String, Object?> update) {
    if (update['name'] case final String n when n.trim().isNotEmpty) {
      return n.trim();
    }
    if (update['toolName'] case final String n when n.trim().isNotEmpty) {
      return n.trim();
    }
    final meta = update['_meta'];
    if (meta is Map) {
      final agy = meta['antigravity'];
      if (agy is Map) {
        final rawToolName = agy['toolName'] ?? agy['tool_name'];
        if (rawToolName is String && rawToolName.trim().isNotEmpty) {
          return rawToolName.trim();
        }
      }
    }
    return switch (update['kind']) {
      'read' => 'read_file',
      'edit' => 'edit_file',
      'execute' => 'run_command',
      'search' => 'grep_search',
      'fetch' => 'read_url_content',
      _ => 'tool',
    };
  }

  static Map<String, Object?> _resolveAcpToolParams(
    Map<String, Object?> update,
  ) {
    final args = update['args'];
    if (args is Map && args.isNotEmpty) {
      return args.cast<String, Object?>();
    }
    final rawInput = update['rawInput'];
    if (rawInput is Map && rawInput.isNotEmpty) {
      return rawInput.cast<String, Object?>();
    }
    final meta = update['_meta'];
    if (meta is Map) {
      final agy = meta['antigravity'];
      if (agy is Map && agy['args'] is Map && (agy['args'] as Map).isNotEmpty) {
        return (agy['args'] as Map).cast<String, Object?>();
      }
    }
    return const <String, Object?>{};
  }

  static ({String? path, String? oldText, String? newText})?
  _extractDiffFromContent(Object? rawContent) {
    if (rawContent is! List) return null;
    for (final item in rawContent) {
      if (item is Map && item['type'] == 'diff') {
        return (
          path: item['path'] as String?,
          oldText: item['oldText'] as String?,
          newText: item['newText'] as String?,
        );
      }
    }
    return null;
  }

  static String _extractToolOutputText(Map<String, Object?> update) {
    final rawOutput = update['rawOutput'];
    final parts = <String>[];
    if (rawOutput is String) {
      if (rawOutput.trim().isNotEmpty) parts.add(rawOutput);
    } else if (rawOutput is Map) {
      final err = rawOutput['error'];
      final out = rawOutput['output'] ?? rawOutput['text'];
      if (err is String && err.trim().isNotEmpty) parts.add(err);
      if (out is String && out.trim().isNotEmpty) parts.add(out);
    }
    if (parts.isEmpty && update['content'] is List) {
      for (final item in update['content'] as List) {
        if (item is Map && item['type'] == 'content') {
          final text = _extractChunkText(item['content']);
          if (text.trim().isNotEmpty) parts.add(text);
        } else if (item is Map && item['type'] == 'text') {
          final text = '${item['text'] ?? ''}';
          if (text.trim().isNotEmpty) parts.add(text);
        }
      }
    }
    if (update['error'] case final String err when err.trim().isNotEmpty) {
      if (!parts.contains(err)) parts.insert(0, err);
    }
    return parts.join('\n').trim();
  }

  /// Maps an ACP `tool_call` / `tool_call_update` payload into Claude Code's
  /// tool schema expected by [ClaudeTranslator] and [ClaudeCodeKernel] by
  /// delegating to [AntigravityTransport.mapTool] with ACP metadata enrichment.
  @visibleForTesting
  static ({
    String name,
    Map<String, Object?> input,
    Map<String, Object?>? structuredResult,
  })
  mapAcpTool(
    String rawName,
    Map<String, Object?> params,
    String output, {
    String defaultCwd = '',
    String? serverName,
    ({String? path, String? oldText, String? newText})? diffContent,
    Object? locations,
    String? title,
  }) {
    final effectiveParams = Map<String, Object?>.of(params);

    String? strIn(Map<String, Object?> map, String key) => switch (map[key]) {
      final String s when s.trim().isNotEmpty => s.trim(),
      _ => null,
    };

    bool hasAnyKey(List<String> keys) =>
        keys.any((k) => strIn(effectiveParams, k) != null);

    String? locationPath() {
      if (locations is List) {
        for (final loc in locations) {
          if (loc is Map && loc['path'] is String) {
            final path = (loc['path'] as String).trim();
            if (path.isNotEmpty) return path;
          }
        }
      }
      return null;
    }

    final trimmedName = rawName.trim();

    if (!hasAnyKey(const [
      'Path',
      'TargetFile',
      'FilePath',
      'file_path',
      'path',
      'AbsolutePath',
      'DirectoryPath',
    ])) {
      final fallbackPath = diffContent?.path?.trim().isNotEmpty == true
          ? diffContent!.path!.trim()
          : locationPath();
      if (fallbackPath != null && fallbackPath.isNotEmpty) {
        effectiveParams['path'] = fallbackPath;
      }
    }

    if (trimmedName == 'edit_file' || trimmedName == 'replace_file_content') {
      final rawEdits = effectiveParams['Edits'] ?? effectiveParams['edits'];
      if (rawEdits is! List || rawEdits.isEmpty) {
        if (!hasAnyKey(const ['Target', 'TargetContent', 'old_string', 'target'])) {
          if (strIn(effectiveParams, 'OldString') case final legacyOld?) {
            effectiveParams['old_string'] = legacyOld;
          } else if (diffContent?.oldText case final oldText?) {
            effectiveParams['old_string'] = oldText;
          }
        }
        if (!hasAnyKey(const [
          'Replacement',
          'ReplacementContent',
          'new_string',
          'replacement',
        ])) {
          if (strIn(effectiveParams, 'NewString') case final legacyNew?) {
            effectiveParams['new_string'] = legacyNew;
          } else if (diffContent?.newText case final newText?) {
            effectiveParams['new_string'] = newText;
          }
        }
      }
    } else if (trimmedName == 'write_file' ||
        trimmedName == 'write_to_file' ||
        trimmedName == 'create_file') {
      if (!effectiveParams.containsKey('Content') &&
          !effectiveParams.containsKey('CodeContent') &&
          !effectiveParams.containsKey('content') &&
          diffContent?.newText != null) {
        effectiveParams['content'] = diffContent!.newText!;
      }
    } else if (trimmedName == 'run_command' ||
        trimmedName == 'execute_command') {
      if (!hasAnyKey(const ['CommandLine', 'Command', 'command']) &&
          title != null &&
          title.trim().isNotEmpty) {
        effectiveParams['command'] = title.trim();
      }
    } else if (trimmedName == 'invoke_subagent' ||
        trimmedName == 'browser_subagent') {
      if (!hasAnyKey(const ['Role', 'TaskName'])) {
        if (strIn(effectiveParams, 'description') case final desc?) {
          effectiveParams['Role'] = desc;
        }
      }
      if (!hasAnyKey(const ['TypeName'])) {
        if (strIn(effectiveParams, 'subagent_type') case final subType?) {
          effectiveParams['TypeName'] = subType;
        }
      }
      if (!hasAnyKey(const ['Prompt', 'Task'])) {
        if (strIn(effectiveParams, 'prompt') case final prompt?) {
          effectiveParams['Prompt'] = prompt;
        }
      }
    }

    final base = AntigravityTransport.mapTool(
      rawName,
      effectiveParams,
      output,
      defaultCwd: defaultCwd,
      serverName: serverName,
    );

    Map<String, Object?> enrichedInput = base.input;
    Map<String, Object?>? enrichedStructured = base.structuredResult;

    if ((base.name == 'Grep' || base.name == 'Glob') &&
        !enrichedInput.containsKey('path')) {
      final searchDir =
          strIn(effectiveParams, 'SearchPath') ??
          strIn(effectiveParams, 'SearchDirectory') ??
          strIn(effectiveParams, 'DirectoryPath') ??
          strIn(effectiveParams, 'Path') ??
          strIn(effectiveParams, 'path');
      if (searchDir != null) {
        enrichedInput = {...enrichedInput, 'path': searchDir};
      }
    }

    if (base.name == 'Write') {
      final isAppend = enrichedInput['append'] == true;
      final filePath = '${enrichedInput['file_path'] ?? ''}';
      final content = '${enrichedInput['content'] ?? ''}';
      final oldText = diffContent?.oldText;
      if (!isAppend &&
          filePath.isNotEmpty &&
          oldText != null &&
          oldText.isNotEmpty) {
        enrichedStructured = {
          'filePath': filePath,
          'originalFile': oldText,
          'structuredPatch': [_buildMinimalHunk(oldText, content)],
        };
      }
    } else if ((base.name == 'Edit' || base.name == 'MultiEdit') &&
        enrichedStructured != null &&
        diffContent?.oldText != null) {
      final nextStructured = Map<String, Object?>.of(enrichedStructured)
        ..['originalFile'] = diffContent!.oldText!;
      if (base.name == 'Edit' &&
          diffContent.newText != null &&
          '${enrichedInput['old_string'] ?? ''}' == diffContent.oldText &&
          '${enrichedInput['new_string'] ?? ''}' == diffContent.newText) {
        nextStructured['structuredPatch'] = [
          _buildMinimalHunk(diffContent.oldText!, diffContent.newText!),
        ];
      }
      enrichedStructured = nextStructured;
    }

    return (
      name: base.name,
      input: enrichedInput,
      structuredResult: enrichedStructured,
    );
  }

  static Map<String, Object?> _buildHunk(
    String oldStr,
    String newStr, {
    int startLine = 1,
  }) {
    final oldLines = oldStr.isEmpty ? const <String>[] : oldStr.split('\n');
    final newLines = newStr.isEmpty ? const <String>[] : newStr.split('\n');
    return {
      'oldStart': startLine,
      'oldLines': oldLines.length,
      'newStart': startLine,
      'newLines': newLines.length,
      'lines': [
        for (final l in oldLines) '-$l',
        for (final l in newLines) '+$l',
      ],
    };
  }

  static Map<String, Object?> _buildMinimalHunk(String oldText, String newText) {
    final oldLines = oldText.isEmpty ? const <String>[] : oldText.split('\n');
    final newLines = newText.isEmpty ? const <String>[] : newText.split('\n');
    var prefix = 0;
    while (prefix < oldLines.length &&
        prefix < newLines.length &&
        oldLines[prefix] == newLines[prefix]) {
      prefix++;
    }
    var oldEnd = oldLines.length;
    var newEnd = newLines.length;
    while (oldEnd > prefix &&
        newEnd > prefix &&
        oldLines[oldEnd - 1] == newLines[newEnd - 1]) {
      oldEnd--;
      newEnd--;
    }
    if (prefix == oldLines.length && prefix == newLines.length) {
      return _buildHunk(oldText, newText);
    }
    final contextStart = math.max(0, prefix - 2);
    final contextEndOld = math.min(oldLines.length, oldEnd + 2);
    final contextEndNew = math.min(newLines.length, newEnd + 2);
    final lines = <String>[
      for (var i = contextStart; i < prefix; i++) ' ${oldLines[i]}',
      for (var i = prefix; i < oldEnd; i++) '-${oldLines[i]}',
      for (var i = prefix; i < newEnd; i++) '+${newLines[i]}',
      for (var i = oldEnd; i < contextEndOld; i++) ' ${oldLines[i]}',
    ];
    return {
      'oldStart': contextStart + 1,
      'oldLines': contextEndOld - contextStart,
      'newStart': contextStart + 1,
      'newLines': contextEndNew - contextStart,
      'lines': lines,
    };
  }

  /// Converts an ACP `session/prompt` `usage` payload into Claude-compatible
  /// `usage` fields.
  @visibleForTesting
  static Map<String, Object?>? convertAcpUsage(Object? rawUsage) {
    if (rawUsage is! Map) return null;
    int readInt(List<String> keys) {
      for (final k in keys) {
        if (rawUsage[k] case final num n) return math.max(0, n.round());
      }
      return 0;
    }

    final inputTokens = readInt(const ['inputTokens', 'input_tokens']);
    final outputTokens = readInt(const ['outputTokens', 'output_tokens']);
    final cacheRead = readInt(const [
      'cachedReadTokens',
      'cache_read_tokens',
      'cache_read_input_tokens',
    ]);
    final cacheCreation = readInt(const [
      'cachedWriteTokens',
      'cache_creation_tokens',
      'cache_creation_input_tokens',
    ]);
    final thinkingTokens = rawUsage['thoughtTokens'] is num
        ? (rawUsage['thoughtTokens'] as num).round()
        : rawUsage['thinking_tokens'] is num
        ? (rawUsage['thinking_tokens'] as num).round()
        : null;
    final totalTokens = readInt(const ['totalTokens', 'total_tokens']);
    if (inputTokens == 0 &&
        outputTokens == 0 &&
        cacheRead == 0 &&
        cacheCreation == 0 &&
        totalTokens == 0) {
      return null;
    }

    return {
      'input_tokens': inputTokens,
      'output_tokens': outputTokens,
      if (cacheCreation > 0) 'cache_creation_input_tokens': cacheCreation,
      if (cacheRead > 0) 'cache_read_input_tokens': cacheRead,
      if (thinkingTokens != null && thinkingTokens > 0)
        'output_tokens_details': {'thinking_tokens': thinkingTokens},
    };
  }
}

// --- Active Turn State Machine ------------------------------------------------

class _AcpActiveTurn {
  _AcpActiveTurn({
    required this.transport,
    required this.turnKey,
    required this.startedAt,
    this.isManualCompact = false,
    this.startedFreshWithSeed = false,
    int initialPeakContextTokens = 0,
    this.allowAutoFailover = true,
  }) : peakContextTokens = initialPeakContextTokens;

  final AntigravityAcpTransport transport;
  final String turnKey;
  final DateTime startedAt;
  final bool isManualCompact;
  final bool startedFreshWithSeed;
  final bool allowAutoFailover;
  final Completer<void> done = Completer<void>();

  final List<String> stderrLines = [];
  Object? _activePromptRpcId;
  bool gotResult = false;
  bool hitQuotaLimit = false;
  String? deferredQuotaError;
  bool streamedAnyResponse = false;
  bool compactBoundaryEmitted = false;
  int peakContextTokens;
  String? lastToolError;
  String? unansweredPermissionError;
  bool sawExitPlanMode = false;
  String? lastPlanPath;
  String? lastPlanContent;

  int _stepSeq = 0;
  int? _currentMessageStep;
  bool _thinkingStarted = false;
  bool _thinkingStopped = false;
  bool _textStarted = false;
  bool _textStopped = false;
  final StringBuffer _thinkingBuffer = StringBuffer();
  final StringBuffer _textBuffer = StringBuffer();

  final Map<String, _TrackedAcpTool> _tools = {};
  final Set<String> _deniedToolIds = {};
  final Map<String, Map<String, String>> _questionAnswers = {};
  final Set<String> _workflowTaskStarted = {};
  final Set<String> _workflowTaskEnded = {};

  Future<void> _hookChain = Future<void>.value();
  int _pendingHooks = 0;
  bool _hooksCancelled = false;

  void cancelHooks() {
    _hooksCancelled = true;
  }

  void _enqueueHook(Future<void> Function() action) {
    if (_hooksCancelled || transport._closed || transport._interrupted) {
      return;
    }
    _pendingHooks++;
    _hookChain = _hookChain
        .then((_) {
          if (_hooksCancelled ||
              transport._closed ||
              transport._interrupted) {
            return Future<void>.value();
          }
          return action();
        })
        .catchError((Object _) {})
        .whenComplete(() {
          _pendingHooks--;
        });
  }

  static bool _isEditHookTool(String mappedName) => const {
    'Edit',
    'Write',
    'MultiEdit',
    'NotebookEdit',
  }.contains(mappedName);

  static String? _editTargetPath(Map<String, Object?> input) {
    final raw = input['file_path'] ?? input['notebook_path'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  bool _isPlanFilePath(String path) =>
      ClaudeTranslator.isPlanPath(path) ||
      (transport._permissionMode == 'plan' &&
          p.basename(path).toLowerCase() == 'implementation_plan.md');

  static bool _isPermissionDenialError(String text) {
    final lower = text.toLowerCase();
    return lower.contains('permission check failed') ||
        lower.contains('user denied permission');
  }

  void _emitAndLog(Map<String, Object?> message, {bool persist = false}) {
    transport._emit(message);
    if (persist) {
      transport._sessionLog?.append(message);
    }
  }

  void recordContextUsage(int used, {int? rawMaxTokens}) {
    if (!isManualCompact &&
        !startedFreshWithSeed &&
        !compactBoundaryEmitted &&
        peakContextTokens > 60000 &&
        used > 0 &&
        used < (peakContextTokens * 0.55).round()) {
      compactBoundaryEmitted = true;
      final preTokens = peakContextTokens;
      peakContextTokens = used;
      _emitAndLog({
        'type': 'system',
        'subtype': 'compact_boundary',
        'uuid': 'agy-compact-$turnKey-${++_stepSeq}',
        'compact_metadata': {
          'trigger': 'auto',
          'pre_tokens': preTokens,
          'post_tokens': used,
        },
      }, persist: true);
    } else if (used > peakContextTokens) {
      peakContextTokens = used;
    }
  }

  void _ensureMessageStarted() {
    if (_currentMessageStep != null) return;
    final step = ++_stepSeq;
    _currentMessageStep = step;
    _thinkingStarted = false;
    _thinkingStopped = false;
    _textStarted = false;
    _textStopped = false;
    _thinkingBuffer.clear();
    _textBuffer.clear();
    transport._emit({
      'type': 'stream_event',
      'event': {
        'type': 'message_start',
        'message': {
          'id': 'agy-$turnKey-$step',
          'model': transport._model,
          'usage': const <String, Object?>{},
        },
      },
    });
  }

  void finishCurrentMessage() {
    final step = _currentMessageStep;
    if (step == null) return;
    _currentMessageStep = null;

    if (_thinkingStarted && !_thinkingStopped) {
      _thinkingStopped = true;
      transport._emit({
        'type': 'stream_event',
        'event': {'type': 'content_block_stop', 'index': 0},
      });
    }
    if (_textStarted && !_textStopped) {
      _textStopped = true;
      transport._emit({
        'type': 'stream_event',
        'event': {'type': 'content_block_stop', 'index': 1},
      });
    }
    transport._emit({
      'type': 'stream_event',
      'event': {'type': 'message_stop'},
    });

    final fullThinking = _thinkingBuffer.toString();
    final fullText = _textBuffer.toString();
    if (fullThinking.isNotEmpty || fullText.isNotEmpty) {
      _emitAndLog({
        'type': 'assistant',
        'uuid': 'agy-msg-$turnKey-$step',
        'message': {
          'id': 'agy-$turnKey-$step',
          'model': transport._model,
          'role': 'assistant',
          'content': [
            if (fullThinking.isNotEmpty)
              {'type': 'thinking', 'thinking': fullThinking},
            if (fullText.isNotEmpty) {'type': 'text', 'text': fullText},
          ],
        },
      }, persist: true);
    }
    _thinkingBuffer.clear();
    _textBuffer.clear();
  }

  void handleThoughtDelta(String text) {
    _ensureMessageStarted();
    if (!_thinkingStarted) {
      _thinkingStarted = true;
      transport._emit({
        'type': 'stream_event',
        'event': {
          'type': 'content_block_start',
          'index': 0,
          'content_block': const {'type': 'thinking'},
        },
      });
    }
    _thinkingBuffer.write(text);
    transport._emit({
      'type': 'stream_event',
      'event': {
        'type': 'content_block_delta',
        'index': 0,
        'delta': {'type': 'thinking_delta', 'thinking': text},
      },
    });
  }

  void handleTextDelta(String text) {
    streamedAnyResponse = true;
    unansweredPermissionError = null;
    _ensureMessageStarted();
    if (_thinkingStarted && !_thinkingStopped) {
      _thinkingStopped = true;
      transport._emit({
        'type': 'stream_event',
        'event': {'type': 'content_block_stop', 'index': 0},
      });
    }
    if (!_textStarted) {
      _textStarted = true;
      transport._emit({
        'type': 'stream_event',
        'event': {
          'type': 'content_block_start',
          'index': 1,
          'content_block': const {'type': 'text'},
        },
      });
    }
    _textBuffer.write(text);
    transport._emit({
      'type': 'stream_event',
      'event': {
        'type': 'content_block_delta',
        'index': 1,
        'delta': {'type': 'text_delta', 'text': text},
      },
    });
  }

  void markToolPermissionDenied(String toolCallId) {
    _deniedToolIds.add(toolCallId);
  }

  void recordQuestionAnswers(
    String toolCallId,
    Map<String, String>? answers,
  ) {
    if (answers != null && answers.isNotEmpty) {
      _questionAnswers[toolCallId] = answers;
    }
  }

  ({
    String name,
    Map<String, Object?> input,
    Map<String, Object?>? structuredResult,
  })
  ensureToolStartedFromUpdate(
    Map<String, Object?> update, {
    String? overrideId,
  }) {
    final toolId =
        overrideId ??
        (update['toolCallId'] as String?) ??
        'acp-tool-$turnKey-${++_stepSeq}';
    final rawName = AntigravityAcpTransport._resolveAcpToolName(update);
    final rawParams = AntigravityAcpTransport._resolveAcpToolParams(update);
    final serverName =
        (update['serverName'] as String?) ?? (update['server_name'] as String?);
    final diffContent = AntigravityAcpTransport._extractDiffFromContent(
      update['content'],
    );
    final locations = update['locations'];
    final title = update['title'] as String?;

    final existing = _tools[toolId];
    if (existing != null && existing.emittedActive) {
      if (rawParams.isNotEmpty) {
        existing.rawParams = {...existing.rawParams, ...rawParams};
      }
      if (diffContent != null) existing.diffContent = diffContent;
      if (locations != null) existing.locations = locations;
      if (title != null && title.isNotEmpty) existing.title = title;
      if (serverName != null && serverName.isNotEmpty) {
        existing.serverName = serverName;
      }
      return (
        name: existing.mappedName,
        input: existing.input,
        structuredResult: existing.structuredResult,
      );
    }

    finishCurrentMessage();
    final parentId = update['parentToolCallId'] as String?;
    final mapped = AntigravityAcpTransport.mapAcpTool(
      rawName,
      rawParams,
      '',
      defaultCwd: transport.launch.cwd,
      serverName: serverName,
      diffContent: diffContent,
      locations: locations,
      title: title,
    );

    final tracked = _tools[toolId] ??= _TrackedAcpTool(
      toolId: toolId,
      rawName: rawName,
      mappedName: mapped.name,
      rawParams: Map<String, Object?>.of(rawParams),
      input: mapped.input,
      structuredResult: mapped.structuredResult,
      serverName: serverName,
      diffContent: diffContent,
      locations: locations,
      title: title,
      parentToolUseId: parentId,
    );
    tracked
      ..rawName = rawName
      ..mappedName = mapped.name
      ..rawParams = Map<String, Object?>.of(rawParams)
      ..input = mapped.input
      ..structuredResult = mapped.structuredResult
      ..serverName = serverName
      ..diffContent = diffContent
      ..locations = locations
      ..title = title;

    if (!tracked.emittedActive) {
      tracked.emittedActive = true;
      if (mapped.name == 'ExitPlanMode') {
        sawExitPlanMode = true;
      } else if (_isEditHookTool(mapped.name)) {
        final path = _editTargetPath(mapped.input);
        if (path != null && !_isPlanFilePath(path)) {
          if (transport
              ._matchingHookCallbackIds('PreToolUse', mapped.name)
              .isNotEmpty) {
            tracked.preHookSent = true;
            _enqueueHook(
              () => transport._dispatchEditHooks(
                'PreToolUse',
                toolName: mapped.name,
                toolInput: mapped.input,
                toolUseId: toolId,
                isCancelled: () => _hooksCancelled,
              ),
            );
          }
        }
      }
      _emitAndLog({
        'type': 'assistant',
        'uuid': 'agy-tool-msg-$turnKey-${++_stepSeq}',
        if (parentId != null && parentId.isNotEmpty)
          'parent_tool_use_id': parentId,
        'message': {
          'id': 'agy-tool-msg-$turnKey-$_stepSeq',
          'model': transport._model,
          'role': 'assistant',
          'content': [
            {
              'type': 'tool_use',
              'id': toolId,
              'name': mapped.name,
              'input': mapped.input,
            },
          ],
        },
      }, persist: true);

      if (mapped.name == 'Workflow') {
        _workflowTaskStarted.add(toolId);
        final wfTitle =
            '${mapped.input['name'] ?? ''}'.trim().isNotEmpty
                ? '${mapped.input['name']}'.trim()
                : 'Workflow';
        transport._emit({
          'type': 'system',
          'subtype': 'task_started',
          'uuid': 'agy-wf-start-$turnKey-${++_stepSeq}',
          'task_id': toolId,
          'tool_use_id': toolId,
          'task_type': 'local_workflow',
          'description': wfTitle,
        });
      }
    }
    return mapped;
  }

  void handleToolUpdate(Map<String, Object?> update) {
    final toolId =
        (update['toolCallId'] as String?) ?? 'acp-tool-$turnKey-${++_stepSeq}';
    final status = '${update['status'] ?? ''}'.trim().toLowerCase();
    final mappedStart = ensureToolStartedFromUpdate(update, overrideId: toolId);
    final tracked = _tools[toolId]!;

    if (mappedStart.name == 'AskUserQuestion' && status == 'pending') {
      transport._openAskQuestionControl(
        toolCallId: toolId,
        normalizedInput: mappedStart.input,
      );
      return;
    }

    final isTerminal =
        status == 'completed' ||
        status == 'failed' ||
        status == 'error' ||
        status == 'cancelled';
    if (!isTerminal || tracked.emittedDone) return;
    tracked.emittedDone = true;

    final isError =
        status == 'failed' ||
        status == 'error' ||
        status == 'cancelled' ||
        _deniedToolIds.contains(toolId);
    final rawOutput = AntigravityAcpTransport._extractToolOutputText(update);
    final cleanedOutput = AntigravityTransport.cleanToolOutput(
      tracked.rawName,
      rawOutput,
    );
    if (isError && cleanedOutput.isNotEmpty) {
      lastToolError = cleanedOutput;
      if (_isPermissionDenialError(cleanedOutput)) {
        unansweredPermissionError = cleanedOutput;
      }
    }

    final mappedFinal = AntigravityAcpTransport.mapAcpTool(
      tracked.rawName,
      tracked.rawParams,
      cleanedOutput,
      defaultCwd: transport.launch.cwd,
      serverName: tracked.serverName,
      diffContent: tracked.diffContent,
      locations: tracked.locations,
      title: tracked.title,
    );

    if (_isEditHookTool(tracked.mappedName)) {
      final path = _editTargetPath(mappedFinal.input);
      if (path != null && _isPlanFilePath(path)) {
        if (!isError) {
          lastPlanPath = path;
          if (tracked.mappedName == 'Write') {
            if (mappedFinal.input['content'] case final String text
                when text.isNotEmpty) {
              lastPlanContent = text;
            }
          } else {
            lastPlanContent = null;
          }
        }
      } else if (path != null && !tracked.postHookSent) {
        tracked.postHookSent = true;
        final postEvent = isError ? 'PostToolUseFailure' : 'PostToolUse';
        final hasPre =
            !tracked.preHookSent &&
            transport
                ._matchingHookCallbackIds('PreToolUse', tracked.mappedName)
                .isNotEmpty;
        final hasPost = transport
            ._matchingHookCallbackIds(postEvent, tracked.mappedName)
            .isNotEmpty;
        if (hasPre) {
          tracked.preHookSent = true;
          _enqueueHook(
            () => transport._dispatchEditHooks(
              'PreToolUse',
              toolName: tracked.mappedName,
              toolInput: mappedFinal.input,
              toolUseId: toolId,
              isCancelled: () => _hooksCancelled,
            ),
          );
        }
        if (hasPost) {
          _enqueueHook(
            () => transport._dispatchEditHooks(
              postEvent,
              toolName: tracked.mappedName,
              toolInput: mappedFinal.input,
              toolUseId: toolId,
              isCancelled: () => _hooksCancelled,
            ),
          );
        }
      }
    }

    final isPlanExitInPlanMode =
        tracked.mappedName == 'ExitPlanMode' &&
        transport._permissionMode == 'plan';
    final resultContent = isPlanExitInPlanMode
        ? ClaudeTranslator.planPresented
        : cleanedOutput;
    final resultIsError = isPlanExitInPlanMode ? true : isError;
    final structuredResult = tracked.mappedName == 'AskUserQuestion'
        ? switch (_questionAnswers[toolId]) {
            final ans? when ans.isNotEmpty => {'answers': ans},
            _ => mappedFinal.structuredResult,
          }
        : mappedFinal.structuredResult;
    tracked.lastOutput = resultContent;
    tracked.isError = resultIsError;

    _emitAndLog({
      'type': 'user',
      'uuid': 'agy-tool-res-$turnKey-${++_stepSeq}',
      if (tracked.parentToolUseId != null && tracked.parentToolUseId!.isNotEmpty)
        'parent_tool_use_id': tracked.parentToolUseId,
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': toolId,
            'content': resultContent,
            'is_error': resultIsError,
          },
        ],
      },
      if (!resultIsError && structuredResult != null)
        'tool_use_result': structuredResult,
    }, persist: true);

    if (tracked.mappedName == 'Workflow' &&
        _workflowTaskStarted.contains(toolId) &&
        _workflowTaskEnded.add(toolId)) {
      _emitWorkflowNotification(
        toolId: toolId,
        status: resultIsError ? 'failed' : 'completed',
        summary: resultContent.isNotEmpty
            ? resultContent
            : (resultIsError ? 'Workflow failed' : 'Workflow completed'),
      );
    }
  }

  void _emitWorkflowNotification({
    required String toolId,
    required String status,
    required String summary,
  }) {
    transport._emit({
      'type': 'system',
      'subtype': 'task_notification',
      'uuid': 'agy-wf-done-$turnKey-${++_stepSeq}',
      'task_id': toolId,
      'tool_use_id': toolId,
      'status': status,
      'summary': summary,
    });
  }

  void _finishOpenWorkflows({bool aborted = false}) {
    for (final toolId in _workflowTaskStarted) {
      if (!_workflowTaskEnded.add(toolId)) continue;
      final tracked = _tools[toolId];
      final status = aborted
          ? 'stopped'
          : (tracked?.isError == true ? 'failed' : 'completed');
      final out = tracked?.lastOutput ?? '';
      _emitWorkflowNotification(
        toolId: toolId,
        status: status,
        summary: out.isNotEmpty ? out : 'Workflow $status',
      );
    }
  }

  void handlePlanUpdate(Map<String, Object?> update) {
    final entries = update['entries'];
    if (entries is! List || entries.isEmpty) return;
    final todos = <Map<String, Object?>>[
      for (final raw in entries)
        if (raw is Map && raw['content'] is String)
          {
            'content': raw['content'],
            'status': '${raw['status'] ?? 'pending'}',
            'activeForm': raw['content'],
          },
    ];
    if (todos.isEmpty) return;
    finishCurrentMessage();
    final toolId = 'acp-plan-$turnKey-${++_stepSeq}';
    _emitAndLog({
      'type': 'assistant',
      'uuid': 'agy-plan-msg-$turnKey-$_stepSeq',
      'message': {
        'id': 'agy-plan-msg-$turnKey-$_stepSeq',
        'model': transport._model,
        'role': 'assistant',
        'content': [
          {
            'type': 'tool_use',
            'id': toolId,
            'name': 'TodoWrite',
            'input': {'todos': todos},
          },
        ],
      },
    }, persist: true);
    _emitAndLog({
      'type': 'user',
      'uuid': 'agy-plan-res-$turnKey-$_stepSeq',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': toolId,
            'content': '',
            'is_error': false,
          },
        ],
      },
    }, persist: true);
  }

  Future<void> runPrompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    await _dispatchPrompt(sessionId, promptBlocks);
    await done.future;
  }

  Future<void> sendFollowUpPrompt(String sessionId, String text) async {
    await _dispatchPrompt(sessionId, [
      {'type': 'text', 'text': text},
    ]);
  }

  Future<void> _dispatchPrompt(
    String sessionId,
    List<Map<String, Object?>> promptBlocks,
  ) async {
    Object? myRpcId;
    try {
      final result = await transport._sendRpc(
        'session/prompt',
        {'sessionId': sessionId, 'prompt': promptBlocks},
        onIdAssigned: (id) {
          myRpcId = id;
          _activePromptRpcId = id;
        },
      );
      if (myRpcId != _activePromptRpcId) {
        // Superseded by a follow-up prompt (e.g. after ask_question answer).
        return;
      }
      if (transport._pendingQuestions.isNotEmpty) {
        // Initial prompt returned while waiting for AskUserQuestion UI reply.
        _activePromptRpcId = null;
        return;
      }
      _onPromptResult(result);
    } on _AcpRpcException catch (error) {
      if (myRpcId != _activePromptRpcId) return;
      _onPromptError(error.message);
    } on Object catch (error) {
      if (myRpcId != _activePromptRpcId) return;
      _onPromptError('$error');
    }
  }

  void _onPromptResult(Map<String, Object?> result) {
    if (gotResult || done.isCompleted) return;
    gotResult = true;
    finishCurrentMessage();
    _settlePendingTools(isError: false);

    final stopReason = '${result['stopReason'] ?? 'end_turn'}'.trim();
    final usage = AntigravityAcpTransport.convertAcpUsage(result['usage']);
    final isCancelled = stopReason == 'cancelled' || transport._interrupted;
    final isRefusal = stopReason == 'refusal';

    if (_pendingHooks <= 0) {
      _emitResultAndComplete(
        isError: isRefusal,
        isCancelled: isCancelled,
        responseText: isRefusal ? 'Request refused by model' : '',
        errorText: isRefusal ? 'Request refused by model' : '',
        usage: usage,
      );
    } else {
      unawaited(
        _finalizeResultAsync(
          isError: isRefusal,
          isCancelled: isCancelled,
          responseText: isRefusal ? 'Request refused by model' : '',
          errorText: isRefusal ? 'Request refused by model' : '',
          usage: usage,
        ),
      );
    }
  }

  void _onPromptError(String errorText) {
    if (gotResult || done.isCompleted) return;
    gotResult = true;
    finishCurrentMessage();
    _settlePendingTools(isError: true);

    if (allowAutoFailover &&
        !streamedAnyResponse &&
        !transport._interrupted &&
        AntigravityAccounts.instance.autoSwitch.enabled) {
      final lower = errorText.toLowerCase();
      if (lower.contains('resource_exhausted') ||
          lower.contains('quota') ||
          lower.contains('rate limit') ||
          lower.contains('too many requests') ||
          lower.contains('429')) {
        hitQuotaLimit = true;
        deferredQuotaError = errorText;
        if (!done.isCompleted) done.complete();
        return;
      }
    }

    _emitResultAndComplete(
      isError: true,
      isCancelled: transport._interrupted,
      responseText: '',
      errorText: errorText,
      usage: null,
    );
  }

  void _settlePendingTools({required bool isError}) {
    for (final tracked in _tools.values) {
      if (tracked.emittedDone) continue;
      tracked.emittedDone = true;
      _emitAndLog({
        'type': 'user',
        'uuid': 'agy-tool-res-$turnKey-${++_stepSeq}',
        'message': {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': tracked.toolId,
              'content': '',
              'is_error': isError || transport._interrupted,
            },
          ],
        },
      }, persist: true);
    }
    _finishOpenWorkflows(aborted: isError || transport._interrupted);
  }

  void _synthesizeExitPlanMode(String planPath, String? planContent) {
    var content = planContent;
    if (content == null || content.isEmpty) {
      try {
        final file = File(planPath);
        if (file.existsSync()) {
          final bytes = file.readAsBytesSync();
          final capped = bytes.length > 16384 ? bytes.sublist(0, 16384) : bytes;
          final decoded = const Utf8Decoder(
            allowMalformed: true,
          ).convert(capped).trim();
          if (decoded.isNotEmpty) content = decoded;
        }
      } on Object {
        // Plan path alone still surfaces the awaiting card.
      }
    }
    final synthId = 'agy-exit-plan-$turnKey';
    _emitAndLog({
      'type': 'assistant',
      'uuid': 'agy-exit-plan-msg-$turnKey',
      'message': {
        'id': 'agy-exit-plan-msg-$turnKey',
        'model': transport._model,
        'role': 'assistant',
        'content': [
          {
            'type': 'tool_use',
            'id': synthId,
            'name': 'ExitPlanMode',
            'input': {
              'planFilePath': planPath,
              if (content != null && content.isNotEmpty) 'plan': content,
            },
          },
        ],
      },
    }, persist: true);
    _emitAndLog({
      'type': 'user',
      'uuid': 'agy-exit-plan-res-$turnKey',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': synthId,
            'content': ClaudeTranslator.planPresented,
            'is_error': true,
          },
        ],
      },
    }, persist: true);
  }

  void _emitResultAndComplete({
    required bool isError,
    required bool isCancelled,
    required String responseText,
    required String errorText,
    required Map<String, Object?>? usage,
  }) {
    if (!isError &&
        !isCancelled &&
        !transport._interrupted &&
        transport._permissionMode == 'plan' &&
        lastPlanPath != null &&
        !sawExitPlanMode) {
      _synthesizeExitPlanMode(lastPlanPath!, lastPlanContent);
    }

    if (!streamedAnyResponse && !isCancelled) {
      if (!isError && lastToolError != null && unansweredPermissionError == null) {
        _emitAndLog({
          'type': 'assistant',
          'uuid': 'agy-final-$turnKey',
          'message': {
            'id': 'agy-final-$turnKey',
            'model': transport._model,
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': '工具执行返回错误：\n```\n$lastToolError\n```'},
            ],
            'usage': ?usage,
          },
        }, persist: true);
      } else if (unansweredPermissionError != null) {
        _emitAndLog({
          'type': 'assistant',
          'uuid': 'agy-perm-abort-$turnKey',
          'message': {
            'id': 'agy-perm-abort-$turnKey',
            'model': transport._model,
            'role': 'assistant',
            'content': [
              {
                'type': 'text',
                'text':
                    '当前工具调用被 Antigravity CLI 权限检查拒绝并中止了本轮执行：\n'
                    '```\n$unansweredPermissionError\n```',
              },
            ],
            'usage': ?usage,
          },
        }, persist: true);
      }
    }

    transport._emit({
      'type': 'result',
      'subtype': isCancelled
          ? 'error_during_execution'
          : isError
          ? 'error'
          : 'success',
      'is_error': isError && !isCancelled,
      'result': isError
          ? (errorText.isNotEmpty
                ? errorText
                : responseText.isNotEmpty
                ? responseText
                : 'Antigravity ACP 执行出错')
          : responseText,
      'duration_ms': transport._elapsedTurnMs(startedAt),
      'usage': ?usage,
      'modelUsage': {
        AntigravityModels.bareModelId(transport._model): {
          'contextWindow': transport._maxContextTokens,
          ...?usage,
        },
      },
    });

    if (!done.isCompleted) {
      done.complete();
    }
  }

  Future<void> _finalizeResultAsync({
    required bool isError,
    required bool isCancelled,
    required String responseText,
    required String errorText,
    required Map<String, Object?>? usage,
  }) async {
    try {
      while (_pendingHooks > 0 &&
          !_hooksCancelled &&
          !transport._closed &&
          !transport._interrupted) {
        await _hookChain;
      }
      _emitResultAndComplete(
        isError: isError,
        isCancelled: isCancelled,
        responseText: responseText,
        errorText: errorText,
        usage: usage,
      );
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  void handleStderr(String line) {
    stderrLines.add(line);
    if (stderrLines.length > 50) {
      stderrLines.removeAt(0);
    }
  }

  void forceInterrupted() {
    if (done.isCompleted) return;
    gotResult = true;
    finishCurrentMessage();
    _settlePendingTools(isError: true);
    _emitResultAndComplete(
      isError: false,
      isCancelled: true,
      responseText: '',
      errorText: '',
      usage: null,
    );
  }

  void handleProcessExit(int exitCode, String stderrSummary) {
    if (done.isCompleted) return;
    finishCurrentMessage();
    _settlePendingTools(isError: true);
    if (!gotResult) {
      gotResult = true;
      final combinedErr = stderrSummary.isNotEmpty
          ? stderrSummary
          : stderrLines.join('\n').trim();
      final isError = !transport._interrupted && exitCode != 0;
      transport._emit({
        'type': 'result',
        'subtype': transport._interrupted || exitCode == 0
            ? 'success'
            : 'error',
        'is_error': isError,
        'result': isError
            ? (combinedErr.isNotEmpty
                  ? combinedErr
                  : 'Antigravity ACP 退出（代码 $exitCode）')
            : '',
        'duration_ms': transport._elapsedTurnMs(startedAt),
      });
    }
    if (!done.isCompleted) done.complete();
  }
}

class _TrackedAcpTool {
  _TrackedAcpTool({
    required this.toolId,
    required this.rawName,
    required this.mappedName,
    required this.rawParams,
    required this.input,
    this.structuredResult,
    this.serverName,
    this.diffContent,
    this.locations,
    this.title,
    this.parentToolUseId,
  });

  final String toolId;
  String rawName;
  String mappedName;
  Map<String, Object?> rawParams;
  Map<String, Object?> input;
  Map<String, Object?>? structuredResult;
  String? serverName;
  ({String? path, String? oldText, String? newText})? diffContent;
  Object? locations;
  String? title;
  final String? parentToolUseId;
  String lastOutput = '';
  bool isError = false;
  bool emittedActive = false;
  bool emittedDone = false;
  bool preHookSent = false;
  bool postHookSent = false;
}

class _PendingAcpPermission {
  const _PendingAcpPermission({
    required this.rpcId,
    required this.toolCallId,
    required this.mappedName,
    required this.options,
  });

  final Object rpcId;
  final String toolCallId;
  final String mappedName;
  final List<({String optionId, String name, String kind})> options;
}

class _PendingAcpQuestion {
  const _PendingAcpQuestion({
    required this.requestId,
    required this.toolCallId,
    required this.input,
  });

  final String requestId;
  final String toolCallId;
  final Map<String, Object?> input;
}

class _AcpRpcException implements Exception {
  const _AcpRpcException(this.code, this.message, {this.data});

  final int code;
  final String message;
  final Object? data;

  @override
  String toString() => message;
}

class _AcpSessionLog {
  _AcpSessionLog({
    required this.paths,
    required this.cwd,
    required this.sessionId,
    required this.persist,
  }) : filePath =
           paths.findSession(sessionId) ?? paths.sessionFile(cwd, sessionId) {
    _loadExistingLeaf();
  }

  final AgentPaths paths;
  final String cwd;
  final String sessionId;
  final bool persist;
  final String filePath;

  String? _leafUuid;
  String? _lastRecordedConvId;
  int _seq = 0;

  static List<String> _readLinesLossySync(File file) {
    final bytes = file.readAsBytesSync();
    final text = const Utf8Decoder(allowMalformed: true).convert(bytes);
    return const LineSplitter().convert(text);
  }

  void _loadExistingLeaf() {
    final file = File(filePath);
    if (!file.existsSync()) return;
    try {
      final lines = _readLinesLossySync(file);
      for (final line in lines.reversed) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map) continue;
          if (_leafUuid == null && decoded['uuid'] is String) {
            _leafUuid = decoded['uuid'] as String;
          }
          if (_lastRecordedConvId == null &&
              decoded['type'] == 'antigravity-conversation' &&
              decoded['conversationId'] is String) {
            final cid = decoded['conversationId'] as String;
            if (cid.isNotEmpty) _lastRecordedConvId = cid;
          }
          if (_leafUuid != null && _lastRecordedConvId != null) {
            break;
          }
        } on Object {
          // Skip malformed JSON line.
        }
      }
    } on Object {
      // Ignore unreadable transcript file.
    }
  }

  String? readLastConversationId() => _lastRecordedConvId;

  void noteConversationId(String convId) {
    if (!persist ||
        convId.isEmpty ||
        convId == sessionId ||
        convId == _lastRecordedConvId) {
      return;
    }
    _lastRecordedConvId = convId;
    _writeRaw({
      'type': 'antigravity-conversation',
      'conversationId': convId,
      'sessionId': sessionId,
    });
  }

  void append(Map<String, Object?> entry) {
    if (!persist) return;
    final uuid =
        (entry['uuid'] as String?) ??
        'agy-$sessionId-${DateTime.now().microsecondsSinceEpoch}-${++_seq}';
    final line = <String, Object?>{
      'parentUuid': _leafUuid,
      'isSidechain': false,
      'userType': 'external',
      'cwd': cwd,
      'sessionId': sessionId,
      'version': agentVersion,
      ...entry,
      if (entry['tool_use_result'] != null && entry['toolUseResult'] == null)
        'toolUseResult': entry['tool_use_result'],
      'uuid': uuid,
      'timestamp':
          entry['timestamp'] ?? DateTime.now().toUtc().toIso8601String(),
    };
    _leafUuid = uuid;
    _writeRaw(line);
  }

  void noteTitle(String title) {
    if (!persist) return;
    _writeRaw({
      'type': 'custom-title',
      'customTitle': title,
      'sessionId': sessionId,
    });
  }

  void _writeRaw(Map<String, Object?> line) {
    try {
      final file = File(filePath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        '${jsonEncode(line)}\n',
        mode: FileMode.append,
        flush: true,
      );
    } on Object {
      // Ignore disk errors.
    }
  }

  int? readLastContextTokens() {
    final file = File(filePath);
    if (!file.existsSync()) return null;
    try {
      for (final line in _readLinesLossySync(file).reversed) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map) continue;
          if (decoded['type'] == 'system' &&
              decoded['subtype'] == 'compact_boundary') {
            final meta = decoded['compact_metadata'];
            if (meta is Map && meta['post_tokens'] is num) {
              return (meta['post_tokens'] as num).round();
            }
            return null;
          }
          if (decoded['type'] != 'assistant') continue;
          final msg = decoded['message'];
          if (msg is! Map) continue;
          final usage = msg['usage'];
          if (usage is! Map) continue;
          final input = (usage['input_tokens'] as num?)?.round() ?? 0;
          final cacheRead =
              (usage['cache_read_input_tokens'] as num?)?.round() ?? 0;
          final cacheCreate =
              (usage['cache_creation_input_tokens'] as num?)?.round() ?? 0;
          final output = (usage['output_tokens'] as num?)?.round() ?? 0;
          final total = input + cacheRead + cacheCreate + output;
          if (total > 0) return total;
        } on Object {
          continue;
        }
      }
    } on Object {
      // Ignore unreadable file errors.
    }
    return null;
  }

  String buildRecentContextSummary({int maxChars = 4000}) {
    final file = File(filePath);
    if (!file.existsSync()) return '';
    try {
      final snippets = <String>[];
      for (final line in _readLinesLossySync(file)) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map) continue;
          final type = decoded['type'];
          final msg = decoded['message'];
          if (msg is! Map) continue;
          final content = msg['content'];
          if (type == 'user' && decoded['toolUseResult'] == null) {
            final text = _extractText(content);
            if (text.isNotEmpty && !text.startsWith('<')) {
              snippets.add('User: $text');
            }
          } else if (type == 'assistant') {
            final text = _extractText(content);
            if (text.isNotEmpty) {
              snippets.add('Assistant: $text');
            }
          }
        } on Object {
          continue;
        }
      }
      if (snippets.isEmpty) return '';
      final joined = snippets.reversed.take(8).toList().reversed.join('\n\n');
      return joined.length > maxChars
          ? joined.substring(joined.length - maxChars)
          : joined;
    } on Object {
      return '';
    }
  }

  static String _extractText(Object? content) {
    if (content is String) return content.trim();
    if (content is List) {
      final parts = <String>[];
      for (final block in content) {
        if (block is Map && block['type'] == 'text') {
          final t = '${block['text'] ?? ''}'.trim();
          if (t.isNotEmpty) parts.add(t);
        }
      }
      return parts.join('\n');
    }
    return '';
  }
}
