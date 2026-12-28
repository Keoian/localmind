import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/features/chat/data/chat_service.dart';
import 'package:localmind/features/chat/data/models/chat_parameters.dart';
import 'package:localmind/features/chat/data/models/mcp_integration.dart';
import 'package:localmind/features/chat/data/models/message.dart' show Message;
import 'package:localmind/features/chat/data/smart_reply_service.dart';
import 'package:localmind/features/chat/data/title_generation_service.dart';
import 'package:localmind/features/chat/data/tools/tool_definition.dart';
import 'package:localmind/features/chat/utils/context_window_trimmer.dart';
import 'package:localmind/features/servers/data/models/server.dart';

// The requests made beside a chat (its title, a suggested next message) send
// the conversation too, and keep to the same context budget.

void main() {
  Future<String?> title(_RecordingChatService service, ChatParameters params) =>
      TitleGenerationService().generateTitleWithLLM(
        chatService: service,
        server: _server,
        modelId: 'model',
        messages: _chat(answerLength: 6000),
        params: params,
      );

  Future<String?> nextMessage(
    _RecordingChatService service,
    ChatParameters params,
  ) => SmartReplyService().generateUserMessage(
    chatService: service,
    server: _server,
    modelId: 'model',
    messages: _chat(answerLength: 6000),
    params: params,
  );

  group('a title request', () {
    test('sends the conversation when it fits', () async {
      final service = _RecordingChatService('Stars and how they form');

      expect(await title(service, _params(8192)), 'Stars and how they form');
      expect(service.requests.single.map((message) => message.id), [
        'user-1',
        'assistant-1',
        'user-2',
        'assistant-2',
        'title-generation-prompt',
      ]);
    });

    test('lets older turns go to fit', () async {
      final service = _RecordingChatService('How stars form');

      expect(await title(service, _params(2400)), 'How stars form');
      final request = service.requests.single;
      expect(request.map((message) => message.id), [
        'user-2',
        'assistant-2',
        'title-generation-prompt',
      ]);
      final tokens = request.fold<int>(
        0,
        (sum, message) => sum + estimateMessageTokens(message),
      );
      expect(tokens + 32, lessThanOrEqualTo(2400));
    });

    test('is not made when no turn fits', () async {
      final service = _RecordingChatService('Unused');

      expect(await title(service, _params(1024)), isNull);
      expect(service.requests, isEmpty);
    });

    test(
      'goes out whole when the context length is only the app default',
      () async {
        final service = _RecordingChatService('Stars and how they form');

        expect(
          await title(service, _params(1024, assumed: true)),
          'Stars and how they form',
        );
        expect(service.requests.single, hasLength(5));
      },
    );
  });

  group('a request for the next user message', () {
    test('sends the conversation when it fits', () async {
      final service = _RecordingChatService('And what happens when they die?');

      expect(
        await nextMessage(service, _params(8192)),
        'And what happens when they die?',
      );
      expect(service.requests.single, hasLength(5));
    });

    test('lets older turns go to fit', () async {
      final service = _RecordingChatService('And what happens when they die?');

      await nextMessage(service, _params(2600));

      expect(service.requests.single.map((message) => message.id), [
        'user-2',
        'assistant-2',
        'ai-user-response-prompt',
      ]);
    });

    test('is not made when no turn fits', () async {
      final service = _RecordingChatService('Unused');

      expect(await nextMessage(service, _params(1024)), isNull);
      expect(service.requests, isEmpty);
    });
  });

  test('a suggestion request is budgeted with its instruction and its '
      'answer', () {
    expect(SmartReplyService.replyTokens, 512);
    for (final matchPersonaTone in [true, false]) {
      final longest = SmartReplyService.instructionFor(
        matchPersonaTone: matchPersonaTone,
        hasTools: true,
      );
      expect(
        SmartReplyService.instructionTokens(matchPersonaTone: matchPersonaTone),
        estimateTextTokens(longest),
      );
      expect(
        estimateTextTokens(longest),
        greaterThanOrEqualTo(
          estimateTextTokens(
            SmartReplyService.instructionFor(
              matchPersonaTone: matchPersonaTone,
              hasTools: false,
            ),
          ),
        ),
      );
    }
  });
}

ChatParameters _params(int contextLength, {bool assumed = false}) =>
    ChatParameters(
      temperature: 0.7,
      topP: 0.9,
      maxTokens: 2048,
      contextLength: contextLength,
      contextLengthExplicit: !assumed,
      contextLengthAssumed: assumed,
    );

/// Two exchanges; the second answer is [answerLength] characters long.
List<Message> _chat({required int answerLength}) => [
  for (final (id, role, content) in [
    ('user-1', MessageRole.user, 'What are stars?'),
    ('assistant-1', MessageRole.assistant, 'b' * 900),
    ('user-2', MessageRole.user, 'How do they form?'),
    ('assistant-2', MessageRole.assistant, 'a' * answerLength),
  ])
    Message(
      id: id,
      conversationId: 'conversation',
      role: role,
      content: content,
      status: MessageStatus.complete,
      createdAt: DateTime.utc(2026, 12, 28),
    ),
];

final _server = Server(
  id: 'server',
  name: 'Server',
  type: ServerType.openAICompatible,
  host: 'localhost',
  port: 8080,
  createdAt: DateTime.utc(2026, 12, 28),
  lastConnectedAt: DateTime.utc(2026, 12, 28),
  status: ConnectionStatus.connected,
);

class _RecordingChatService implements ChatService {
  _RecordingChatService(this.response);

  final String response;
  final requests = <List<Message>>[];

  @override
  Stream<ChatResponse> sendMessage({
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
    List<McpIntegration>? integrations,
    List<ToolDefinition>? tools,
    bool continueGeneration = false,
  }) async* {
    requests.add(messages);
    yield ChatResponse(type: ChatResponseType.message, content: response);
    yield const ChatResponse(type: ChatResponseType.done);
  }

  @override
  void cancelStream() {}
}
