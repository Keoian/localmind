import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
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
import 'package:localmind/features/conversations/data/models/conversation.dart';
import 'package:localmind/features/conversations/providers/conversation_providers.dart'
    as conv;
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/providers/server_providers.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import 'package:localmind/features/voice_mode/providers/voice_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// What a chat really sends with Context shifting on and "Recent messages to
// keep" set, when its replies use tools.
//
// The chat runs through ChatNotifier and OpenAICompatibleChatService; only
// the HTTP layer is replaced, by a server that records each request body and
// answers from a script. What is checked is the `messages` array on the
// wire, after the chat is cut to the context and the chat service has built
// the request.
//
// Messages are named `u` user, `a` assistant, `tc[k]` assistant message with
// k tool calls, `t` tool result.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedServer server;
  late ProviderContainer container;
  late _TestChatNotifier notifier;

  Future<void> start(
    ChatParameters params, {
    List<Message> history = const [],
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    server = _ScriptedServer();
    final dio = Dio()..httpClientAdapter = server;
    final chatService = OpenAICompatibleChatService(dio);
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
        chatProvider.overrideWith(() => _TestChatNotifier(history)),
        chatServiceProvider.overrideWithValue(chatService),
        chatServiceFactoryProvider.overrideWithValue((_) => chatService),
        chatParamsProvider.overrideWithValue(params),
        chatMcpConfigProvider.overrideWith(_McpNotifier.new),
        toolRegistryProvider.overrideWithValue(
          ToolRegistry(providers: [_PageTools()]),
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

  /// Waits for request number [count], approving tool calls on the way.
  Future<void> untilRequest(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (server.requests.length < count) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'request $count was never sent; ${server.requests.length} were. '
          'Last message: '
          '${container.read(chatProvider).messages.last.errorMessage}',
        );
      }
      final approval = container.read(chatProvider).pendingToolApproval;
      if (approval != null) notifier.approveTool(approval, true);
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  Future<void> untilIdle() async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (container.read(chatProvider).isStreaming) {
      if (DateTime.now().isAfter(deadline)) fail('the reply never ended');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  /// Sends [message] and plays the server's script until the reply ends.
  Future<void> turn(String message, {required int untilRequestNumber}) async {
    await notifier.sendMessage(message);
    await untilRequest(untilRequestNumber);
    await untilIdle();
  }

  /// Context shifting on, a server that reports a 1048576 context, and
  /// "Recent messages to keep" at [limit] (null is Auto).
  ChatParameters shifting({int? limit, int? chosenContextLength}) =>
      ChatParameters(
        temperature: 0.7,
        topP: 0.9,
        maxTokens: 4096,
        contextLength: chosenContextLength ?? 1048576,
        contextLengthExplicit: chosenContextLength != null,
        sendMaxTokens: false,
        contextSlidingEnabled: true,
        contextHistoryLimit: limit,
      );

  final twoExchanges = _chain([
    ('u1', MessageRole.user),
    ('a1', MessageRole.assistant),
    ('u2', MessageRole.user),
    ('a2', MessageRole.assistant),
  ]);
  final oneExchange = _chain([
    ('u0', MessageRole.user),
    ('a0', MessageRole.assistant),
  ]);

  test('without tools, 4 keeps the exchange before the new message', () async {
    await start(shifting(limit: 4), history: twoExchanges);
    server.script([_Reply.text('a3')]);

    await turn('u3', untilRequestNumber: 1);

    expect(server.sent(1), 'u2 a2 u3');
  });

  for (final limit in [4, 8, null]) {
    test('a turn that used tools is sent whole with the next message '
        '(${limit ?? 'Auto'})', () async {
      await start(shifting(limit: limit));
      server.script([
        _Reply.calls(1),
        _Reply.calls(2),
        _Reply.text('a1'),
        _Reply.text('a2'),
      ]);

      await turn('u1', untilRequestNumber: 3);

      expect(server.sent(1), 'u1');
      expect(server.sent(2), 'u1 tc[1] t');
      expect(server.sent(3), 'u1 tc[1] t tc[2] t t');
      // The turn is stored as seven messages and is one question and one
      // reply to the limit.
      expect(_names(container.read(chatProvider).messages), [
        'u1',
        'tc[1]',
        't',
        'tc[2]',
        't',
        't',
        'a1',
      ]);

      await turn('u2', untilRequestNumber: 4);

      expect(server.sent(4), 'u1 tc[1] t tc[2] t t a1 u2');
    });
  }

  test('with 4, the turn before the last one gives way', () async {
    await start(shifting(limit: 4));
    server.script([
      _Reply.calls(2),
      _Reply.text('a1'),
      _Reply.calls(1),
      _Reply.text('a2'),
      _Reply.text('a3'),
    ]);

    await turn('u1', untilRequestNumber: 2);
    await turn('u2', untilRequestNumber: 4);
    await turn('u3', untilRequestNumber: 5);

    expect(server.sent(3), 'u1 tc[2] t t a1 u2');
    expect(server.sent(4), 'u1 tc[2] t t a1 u2 tc[1] t');
    expect(server.sent(5), 'u2 tc[1] t a2 u3');
  });

  for (final calls in [2, 3]) {
    test('with 4, a follow-up after a round of $calls calls keeps its '
        'question and the exchange before', () async {
      await start(shifting(limit: 4), history: oneExchange);
      server.script([_Reply.calls(calls), _Reply.text('a1')]);

      await turn('u1', untilRequestNumber: 2);

      final results = List.filled(calls, 't').join(' ');
      expect(server.sent(1), 'u0 a0 u1');
      expect(server.sent(2), 'u0 a0 u1 tc[$calls] $results');
      expect(
        server.roles(2),
        'system user assistant user assistant ${List.filled(calls, 'tool').join(' ')}',
      );
    });
  }

  test('with Auto, a new message over a chosen context is not sent and '
      'the reply says why', () async {
    await start(shifting(chosenContextLength: 16384), history: twoExchanges);

    // ceil(50100 / 3) + 12 = 16712 estimated tokens.
    await notifier.sendMessage('x' * 50100);
    await untilIdle();

    expect(server.requests, isEmpty);
    final reply = container.read(chatProvider).messages.last;
    expect(reply.status, MessageStatus.error);
    expect(reply.errorMessage, startsWith('The context is full'));
  });
}

/// What one reply of the scripted server is.
class _Reply {
  const _Reply.text(String this.text) : calls = 0;
  const _Reply.calls(this.calls) : text = null;

  final String? text;
  final int calls;
}

/// Records the body of every chat request and answers from a script.
class _ScriptedServer implements HttpClientAdapter {
  final requests = <List<Map<String, dynamic>>>[];
  final _script = <_Reply>[];
  var _callCount = 0;

  void script(List<_Reply> replies) => _script.addAll(replies);

  /// The messages of request [number] after the system prompt.
  String sent(int number) => requests[number - 1]
      .where((message) => message['role'] != 'system')
      .map(_name)
      .join(' ');

  String roles(int number) =>
      requests[number - 1].map((message) => message['role']).join(' ');

  static String _name(Map<String, dynamic> message) {
    final calls = message['tool_calls'] as List?;
    if (calls != null && calls.isNotEmpty) return 'tc[${calls.length}]';
    if (message['role'] == 'tool') return 't';
    final content = message['content'];
    final text = content is String ? content : jsonEncode(content);
    return text.length > 40 ? 'u_long' : text;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = options.data as Map<String, dynamic>;
    requests.add([
      for (final message in body['messages'] as List)
        Map<String, dynamic>.from(message as Map),
    ]);
    if (_script.isEmpty) {
      fail('request ${requests.length} has no scripted reply');
    }
    final reply = _script.removeAt(0);
    final tools = body['tools'] as List?;
    final toolName = tools == null
        ? null
        : ((tools.first as Map)['function'] as Map)['name'] as String;

    final chunks = <Map<String, dynamic>>[];
    if (reply.text != null) {
      chunks.add({'role': 'assistant', 'content': reply.text});
    } else {
      chunks.add({'role': 'assistant', 'content': null});
      for (var index = 0; index < reply.calls; index++) {
        _callCount++;
        chunks.add({
          'tool_calls': [
            {
              'index': index,
              'id': 'call_$_callCount',
              'type': 'function',
              'function': {
                'name': toolName,
                'arguments': jsonEncode({'page': _callCount}),
              },
            },
          ],
        });
      }
    }
    final buffer = StringBuffer();
    void chunk(Map<String, dynamic> delta, String? finish) {
      buffer.write(
        'data: ${jsonEncode({
          'id': 'chatcmpl-test',
          'object': 'chat.completion.chunk',
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': finish},
          ],
        })}\n\n',
      );
    }

    for (final delta in chunks) {
      chunk(delta, null);
    }
    chunk({}, reply.text != null ? 'stop' : 'tool_calls');
    buffer.write('data: [DONE]\n\n');
    return ResponseBody.fromString(
      buffer.toString(),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The chat's messages named like the requests are.
List<String> _names(List<Message> messages) => [
  for (final message in messages)
    if (message.toolCalls?.isNotEmpty ?? false)
      'tc[${message.toolCalls!.length}]'
    else if (message.role == MessageRole.tool)
      't'
    else
      message.content,
];

final _server = Server(
  id: 'remote',
  name: 'Remote',
  type: ServerType.openAICompatible,
  host: '127.0.0.1',
  port: 8080,
  createdAt: DateTime.utc(2026, 12, 30),
  lastConnectedAt: DateTime.utc(2026, 12, 30),
  status: ConnectionStatus.connected,
);

final _conversation = Conversation(
  id: 'conversation',
  title: 'Chat',
  createdAt: DateTime.utc(2026, 12, 30),
  updatedAt: DateTime.utc(2026, 12, 30),
);

/// A chat of plain messages, each the reply to the one before. A message's
/// content is its name.
List<Message> _chain(List<(String, MessageRole)> entries) {
  final messages = <Message>[];
  for (final (name, role) in entries) {
    messages.add(
      Message(
        id: name,
        conversationId: 'conversation',
        role: role,
        content: name,
        createdAt: DateTime.utc(2026, 12, 30),
        variantGroupId: name,
        threadOrder: messages.length,
        isActiveVariant: true,
        parentMessageId: messages.isEmpty ? null : messages.last.id,
      ),
    );
  }
  return messages;
}

class _TestChatNotifier extends ChatNotifier {
  _TestChatNotifier(this.history);

  final List<Message> history;

  @override
  void enqueueCheckpoint(Message message) {}

  @override
  Future<void> flushCheckpoints() async {}

  @override
  ChatState build() => const ChatState();

  @override
  Future<List<Message>> loadConversationMessages(String conversationId) async =>
      history;

  @override
  Future<void> persistMessage(Message message) async {}
}

class _PageTools implements ToolProvider {
  @override
  Future<List<ToolDefinition>> listTools() async => const [
    ToolDefinition(
      name: 'fetch',
      description: 'Fetch a web page.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'page': {'type': 'integer'},
        },
      },
      providerType: ToolProviderType.mcp,
      providerRef: 'Test server',
      providerUrl: 'http://tools.test/mcp',
    ),
  ];

  @override
  Future<ToolExecutionResult> execute(
    String name,
    Map<String, dynamic> args,
  ) async => ToolExecutionResult.success('Page ${args['page']}');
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
