import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/core/providers/app_providers.dart';
import 'package:localmind/core/providers/chat_background_service_provider.dart';
import 'package:localmind/core/providers/storage_providers.dart';
import 'package:localmind/core/services/chat_background_service.dart';
import 'package:localmind/features/chat/data/chat_service.dart';
import 'package:localmind/features/chat/data/models/chat_parameters.dart';
import 'package:localmind/features/chat/data/models/message.dart' show Message;
import 'package:localmind/features/chat/data/tools/tool_definition.dart';
import 'package:localmind/features/chat/data/tools/tool_registry.dart';
import 'package:localmind/features/chat/providers/chat_mcp_providers.dart';
import 'package:localmind/features/chat/providers/chat_notifier.dart';
import 'package:localmind/features/chat/providers/chat_params_providers.dart';
import 'package:localmind/features/chat/providers/chat_service_providers.dart';
import 'package:localmind/features/chat/providers/model_selection_providers.dart';
import 'package:localmind/features/chat/providers/tooling_providers.dart';
import 'package:localmind/features/chat/utils/context_window_trimmer.dart';
import 'package:localmind/features/conversations/data/models/conversation.dart';
import 'package:localmind/features/conversations/providers/conversation_providers.dart'
    as conv;
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/providers/server_providers.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import 'package:localmind/features/voice_mode/providers/voice_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A chat whose turn does not fit the context: what is sent, and what is not.

const _question = 'What is known about this medication?';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _RecordingChatService chatService;
  late _PageTools tools;
  late ProviderContainer container;
  late _TestChatNotifier notifier;

  Future<void> start(ChatParameters params) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    chatService = _RecordingChatService();
    tools = _PageTools();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        activeServerProvider.overrideWith(_ServerNotifier.new),
        activeChatTargetProvider.overrideWithValue(
          ActiveChatTarget(
            server: _server,
            selectedModel: null,
            effectiveModelId: 'default',
            modelLabel: 'Default model',
          ),
        ),
        chatProvider.overrideWith(_TestChatNotifier.new),
        chatServiceProvider.overrideWithValue(chatService),
        chatServiceFactoryProvider.overrideWithValue((_) => chatService),
        chatParamsProvider.overrideWithValue(params),
        chatMcpConfigProvider.overrideWith(_McpNotifier.new),
        toolRegistryProvider.overrideWithValue(
          ToolRegistry(providers: [tools]),
        ),
        chatBackgroundServiceProvider.overrideWithValue(_NoBackgroundService()),
        settingsProvider.overrideWith(_SettingsNotifier.new),
        voiceModeProvider.overrideWith(_IdleVoiceModeNotifier.new),
        conv.conversationsProvider.overrideWith(_ConversationsNotifier.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(conv.conversationsProvider.future);
    notifier = container.read(chatProvider.notifier) as _TestChatNotifier;
    await notifier.loadConversation(_conversation);
    container.read(chatMcpConfigProvider.notifier).setEnabled(true);
  }

  /// Ends the current reply with a call to fetch a page and approves it.
  Future<void> fetchAPage() async {
    chatService.emitToolCall('fetch');
    await chatService.finish();
    await _pump();
    final approval = container.read(chatProvider).pendingToolApproval!;
    notifier.approveTool(approval, true);
    await _pump();
  }

  /// A context far smaller than a fetched page, as the user set it.
  ChatParameters small({int contextLength = 4096, bool assumed = false}) =>
      ChatParameters(
        temperature: 0.7,
        topP: 0.9,
        maxTokens: 4096,
        contextLength: contextLength,
        contextLengthExplicit: !assumed,
        contextLengthAssumed: assumed,
      );

  test('every tool follow-up still carries the question', () async {
    await start(small());
    await notifier.sendMessage(_question);
    await _pump();
    expect(chatService.requests, hasLength(1));

    for (var pages = 1; pages <= 3; pages++) {
      await fetchAPage();

      expect(chatService.requests, hasLength(pages + 1), reason: '$pages');
      final request = chatService.requests.last;
      final conversation = request
          .where((message) => message.role != MessageRole.system)
          .toList();
      expect(conversation.first.role, MessageRole.user);
      expect(
        conversation
            .lastWhere((message) => message.role == MessageRole.user)
            .content,
        _question,
      );
      // One page leaves room for the earlier exchange; more do not, and it
      // gives way before anything in the turn does.
      expect(conversation.first.content, pages == 1 ? 'Hi' : _question);
      final calls = [
        for (final message in conversation)
          for (final call in message.toolCalls ?? const []) call.id,
      ];
      final results = conversation
          .where((message) => message.role == MessageRole.tool)
          .toList();
      expect(calls, hasLength(pages));
      expect(results.map((message) => message.toolCallId), calls);
      // Pages that no longer fit are shortened, not dropped.
      final promptTokens =
          estimateToolDefinitionTokens(chatService.offeredTools.last!) +
          request.fold<int>(0, (sum, m) => sum + estimateMessageTokens(m));
      expect(promptTokens, lessThanOrEqualTo(4096));
      if (pages > 1) {
        expect(
          results.every(
            (message) => message.content.endsWith(toolResultTruncationMarker),
          ),
          isTrue,
        );
      }
    }
    expect(tools.fetched, 3);

    chatService.emit('It is used to treat attention disorders.');
    await chatService.finish();
    await _pump();
    final state = container.read(chatProvider);
    expect(state.isStreaming, isFalse);
    expect(state.messages.last.status, MessageStatus.complete);
    // What is stored is the whole page; only the request was shortened.
    expect(
      state.messages
          .where((message) => message.role == MessageRole.tool)
          .every((message) => message.content == _page),
      isTrue,
    );
  });

  test('a question too long for the context is not sent', () async {
    await start(small(contextLength: 1024));
    await notifier.sendMessage('q' * 6000);
    await _pump();

    expect(chatService.requests, isEmpty);
    final state = container.read(chatProvider);
    expect(state.isStreaming, isFalse);
    final reply = state.messages.last;
    expect(reply.role, MessageRole.assistant);
    expect(reply.status, MessageStatus.error);
    expect(reply.errorMessage, startsWith('The context is full'));
    expect(reply.errorMessage, contains('the context length is 1024'));
    // The question stays in the chat, to send again once there is room.
    expect(state.messages[state.messages.length - 2].content, 'q' * 6000);
  });

  test('a follow-up that cannot fit ends the reply with the error', () async {
    await start(small(contextLength: 700));
    await notifier.sendMessage(_question);
    await _pump();
    expect(chatService.requests, hasLength(1));

    var rounds = 0;
    while (rounds < 8) {
      final sentBefore = chatService.requests.length;
      await fetchAPage();
      rounds++;
      if (chatService.requests.length == sentBefore) break;
      // Whatever was sent had the question in it.
      expect(
        chatService.requests.last.map((message) => message.content),
        contains(_question),
      );
    }

    expect(rounds, lessThan(8), reason: 'the context never filled up');
    expect(tools.fetched, rounds);
    final state = container.read(chatProvider);
    expect(state.isStreaming, isFalse);
    expect(state.messages.last.status, MessageStatus.error);
    expect(state.messages.last.errorMessage, startsWith('The context is full'));
  });

  test('a context length that is only the app default does not hold a turn '
      'back', () async {
    await start(small(contextLength: 1024, assumed: true));
    await notifier.sendMessage('q' * 6000);
    await _pump();

    expect(chatService.requests, hasLength(1));
    expect(
      chatService.requests.single.map((message) => message.content),
      contains('q' * 6000),
    );
    expect(container.read(chatProvider).isStreaming, isTrue);
  });

  test('context shifting switched off sends the chat as it is', () async {
    await start(
      small(contextLength: 1024).copyWith(contextSlidingEnabled: false),
    );
    await notifier.sendMessage('q' * 6000);
    await _pump();

    final contents = chatService.requests.single.map((m) => m.content);
    expect(contents, containsAll(['Hi', 'Hey', 'q' * 6000]));
  });

  group('nextTurnPrefix', () {
    Future<void> finishATurnWithOnePage(ChatParameters params) async {
      await start(params);
      await notifier.sendMessage(_question);
      await _pump();
      await fetchAPage();
      chatService.emit('It is used to treat attention disorders.');
      await chatService.finish();
      await _pump();
      expect(container.read(chatProvider).isStreaming, isFalse);
    }

    test('is cut like the chat and keeps the question', () async {
      final params = small();
      await finishATurnWithOnePage(params);

      final prefix = await notifier.nextTurnPrefix(
        params: params,
        addedTokens: 120,
        replyTokens: 512,
      );

      expect(prefix!.fits, isTrue);
      final contents = prefix.messages.map((message) => message.content);
      expect(contents, contains(_question));
      expect(contents.last, 'It is used to treat attention disorders.');
      final promptTokens =
          estimateToolDefinitionTokens(prefix.tools) +
          prefix.messages.fold<int>(0, (s, m) => s + estimateMessageTokens(m));
      expect(promptTokens + 120 + 512, lessThanOrEqualTo(4096));
    });

    test('says when a side request has no room left', () async {
      final params = small(contextLength: 700);
      await finishATurnWithOnePage(params);

      final prefix = await notifier.nextTurnPrefix(
        params: params,
        addedTokens: 120,
        replyTokens: 512,
      );

      expect(prefix!.fits, isFalse);
    });
  });
}

Future<void> _pump() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// What a page fetch returns: far more than a small context holds.
final _page = 'Lorem ipsum dolor sit amet. ' * 250;

final _server = Server(
  id: 'remote',
  name: 'Remote',
  type: ServerType.openAICompatible,
  host: '127.0.0.1',
  port: 8080,
  createdAt: DateTime.utc(2026, 12, 28),
  lastConnectedAt: DateTime.utc(2026, 12, 28),
  status: ConnectionStatus.connected,
);

final _conversation = Conversation(
  id: 'conversation',
  title: 'Chat',
  createdAt: DateTime.utc(2026, 12, 28),
  updatedAt: DateTime.utc(2026, 12, 28),
);

Message _message(
  String id,
  MessageRole role,
  String content, {
  String? parentId,
  int threadOrder = 0,
}) => Message(
  id: id,
  conversationId: 'conversation',
  role: role,
  content: content,
  createdAt: DateTime.utc(2026, 12, 28),
  variantGroupId: id,
  threadOrder: threadOrder,
  isActiveVariant: true,
  parentMessageId: parentId,
);

class _TestChatNotifier extends ChatNotifier {
  final saved = <Message>[];

  @override
  void enqueueCheckpoint(Message message) {}

  @override
  Future<void> flushCheckpoints() async {}

  @override
  ChatState build() => const ChatState();

  @override
  Future<List<Message>> loadConversationMessages(String conversationId) async {
    final seeded = [
      _message('old-user', MessageRole.user, 'Hi'),
      _message(
        'old-assistant',
        MessageRole.assistant,
        'Hey',
        parentId: 'old-user',
        threadOrder: 1,
      ),
    ];
    return seeded.map((message) {
      return saved.lastWhere((s) => s.id == message.id, orElse: () => message);
    }).toList();
  }

  @override
  Future<void> persistMessage(Message message) async {
    saved.add(message);
  }
}

class _RecordingChatService implements ChatService {
  final controllers = <StreamController<ChatResponse>>[];
  final requests = <List<Message>>[];
  final offeredTools = <List<ToolDefinition>?>[];

  void emit(String content) {
    controllers.last.add(
      ChatResponse(type: ChatResponseType.message, content: content),
    );
  }

  void emitToolCall(String name) {
    controllers.last.add(
      ChatResponse(
        type: ChatResponseType.toolCall,
        toolCall: ToolCallData(tool: name, arguments: const {}, output: null),
      ),
    );
  }

  Future<void> finish() async {
    controllers.last.add(const ChatResponse(type: ChatResponseType.done));
    await controllers.last.close();
  }

  @override
  Stream<ChatResponse> sendMessage({
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
    List<McpIntegration>? integrations,
    List<ToolDefinition>? tools,
    bool continueGeneration = false,
  }) {
    final controller = StreamController<ChatResponse>();
    controllers.add(controller);
    requests.add(messages);
    offeredTools.add(tools);
    return controller.stream;
  }

  @override
  void cancelStream() {}
}

class _PageTools implements ToolProvider {
  int fetched = 0;

  @override
  Future<List<ToolDefinition>> listTools() async => const [
    ToolDefinition(
      name: 'fetch',
      description: 'Fetch a web page.',
      inputSchema: {'type': 'object'},
      providerType: ToolProviderType.mcp,
      providerRef: 'Test server',
      providerUrl: 'http://tools.test/mcp',
    ),
  ];

  @override
  Future<ToolExecutionResult> execute(
    String name,
    Map<String, dynamic> args,
  ) async {
    fetched++;
    return ToolExecutionResult.success(_page);
  }
}

class _ConversationsNotifier extends conv.ConversationsNotifier {
  @override
  Future<List<Conversation>> build() async => [_conversation];

  @override
  Future<void> syncConversationStats(
    String id, {
    required int messageCount,
    required int characterCount,
    String? preview,
  }) async {}

  @override
  Future<void> updateTokenCount(String id, int totalTokenCount) async {}

  @override
  Future<void> incrementPromptsProcessed(String id) async {}
}

class _ServerNotifier extends ActiveServerNotifier {
  @override
  Server? build() => _server;
}

class _McpNotifier extends ChatMcpConfigNotifier {
  @override
  ChatMcpConfig build() => const ChatMcpConfig(enabled: false);
}

class _NoBackgroundService extends ChatBackgroundService {
  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}
}

class _SettingsNotifier extends SettingsNotifier {
  @override
  AppSettings build() => AppSettings(
    mcpEnabled: false,
    newChatMcpEnabled: false,
    resumeLastChat: false,
    autoGenerateTitle: false,
    smartReplyEnabled: false,
  );
}

class _IdleVoiceModeNotifier extends VoiceModeNotifier {
  @override
  VoiceModeState build() => const VoiceModeState();
}
