import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/features/chat/data/models/message.dart';
import 'package:localmind/features/chat/data/tools/tool_definition.dart';
import 'package:localmind/features/chat/utils/context_window_trimmer.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';

Message _msg(
  String id,
  MessageRole role,
  String content, {
  List<ToolCallData>? toolCalls,
  String? toolCallId,
  List<String>? attachmentPaths,
}) => Message(
  id: id,
  conversationId: 'conv-1',
  role: role,
  content: content,
  createdAt: DateTime.utc(2026, 12, 21),
  status: MessageStatus.complete,
  toolCalls: toolCalls,
  toolCallId: toolCallId,
  attachmentPaths: attachmentPaths,
);

/// An assistant message that calls [tool] once per id in [callIds].
Message _calls(String id, List<String> callIds, {String tool = 'fetch'}) =>
    _msg(
      id,
      MessageRole.assistant,
      '',
      toolCalls: [
        for (final callId in callIds)
          ToolCallData(
            id: callId,
            toolName: tool,
            arguments: {'url': 'https://example.test/$callId'},
          ),
      ],
    );

Message _result(String callId, String content) =>
    _msg('result-$callId', MessageRole.tool, content, toolCallId: callId);

/// The empty assistant message a reply is streamed into. The chat puts it
/// last in every request it builds.
Message _replySlot() => Message(
  id: 'reply',
  conversationId: 'conv-1',
  role: MessageRole.assistant,
  content: '',
  createdAt: DateTime.utc(2026, 12, 21),
  status: MessageStatus.streaming,
);

int _tokens(Iterable<Message> messages) =>
    messages.fold<int>(0, (sum, m) => sum + estimateMessageTokens(m));

/// Fails unless every tool result in [messages] follows the assistant
/// message that called it and every call has its result.
void _expectCallsAndResultsPaired(List<Message> messages, {String? reason}) {
  final calls = <String>{};
  final results = <String>{};
  for (final message in messages) {
    for (final call in message.toolCalls ?? const <ToolCallData>[]) {
      calls.add(call.id);
    }
    if (message.role == MessageRole.tool) {
      expect(
        calls,
        contains(message.toolCallId),
        reason: 'result without its call. $reason',
      );
      results.add(message.toolCallId!);
    }
  }
  expect(results, calls, reason: 'call without its result. $reason');
}

void main() {
  group('estimateMessageTokens', () {
    test('uses conservative estimate including framing and images', () {
      final plain = _msg('1', MessageRole.user, 'Ciao mondo'); // 10 chars
      // ceil(10 / 3) + 12 = 16
      expect(estimateMessageTokens(plain), 16);

      final withImage = _msg(
        '2',
        MessageRole.user,
        'Ciao mondo',
        attachmentPaths: ['/tmp/photo.png'],
      );
      expect(estimateMessageTokens(withImage), 16 + 256);
    });

    test('counts tool call name and arguments', () {
      final msg = _msg(
        '1',
        MessageRole.assistant,
        '',
        toolCalls: [
          ToolCallData(
            id: 'call-1',
            toolName: 'search',
            arguments: {'q': 'localmind'},
          ),
        ],
      );
      // 'search' (6) + '{"q":"localmind"}' (17) = 23 -> ceil(23/3)+12 = 20
      expect(estimateMessageTokens(msg), 20);
    });
  });

  group('trimMessagesToContextWindow', () {
    test('preserves leading system prompt when history overflows', () {
      final system = _msg(
        'sys',
        MessageRole.system,
        'Translate from English to Italian faithfully.',
      );
      final messages = <Message>[
        system,
        for (var i = 0; i < 20; i++)
          _msg(
            'm$i',
            i.isEven ? MessageRole.user : MessageRole.assistant,
            'Messaggio numero $i con del testo italiano abbastanza lungo da riempire la finestra. ' *
                3,
          ),
        _msg('last', MessageRole.user, 'Translate: Good morning!'),
      ];

      final trimmed = trimMessagesToContextWindow(
        messages: messages,
        contextLength: 1024,
        maxOutputTokens: 256,
      );

      expect(trimmed.first.id, 'sys');
      expect(trimmed.last.id, 'last');
      expect(trimmed.length, lessThan(messages.length));
      final usedTokens = trimmed.fold<int>(
        0,
        (sum, m) => sum + estimateMessageTokens(m),
      );
      // Must fit inside contextLength minus the 256-token reply reserve.
      expect(usedTokens, lessThanOrEqualTo(1024 - 256));
    });

    test('reserves reply headroom when maxOutputTokens is null', () {
      final system = _msg('sys', MessageRole.system, 'Be concise.');
      final messages = <Message>[
        system,
        for (var i = 0; i < 12; i++)
          _msg(
            'm$i',
            i.isEven ? MessageRole.user : MessageRole.assistant,
            'x' * 300,
          ),
        _msg('last', MessageRole.user, 'x' * 300),
      ];

      // contextLength=1000, maxOutputTokens=null -> 20% default reserve (200)
      final trimmed = trimMessagesToContextWindow(
        messages: messages,
        contextLength: 1000,
      );
      final usedTokens = trimmed.fold<int>(
        0,
        (sum, m) => sum + estimateMessageTokens(m),
      );
      expect(trimmed.first.id, 'sys');
      expect(usedTokens, lessThanOrEqualTo(800));
    });

    test('always keeps the newest user message even if larger than budget', () {
      final system = _msg('sys', MessageRole.system, 'System prompt');
      final hugeLast = _msg('last', MessageRole.user, 'a' * 5000);
      final trimmed = trimMessagesToContextWindow(
        messages: [
          system,
          _msg('old', MessageRole.user, 'Earlier question'),
          hugeLast,
        ],
        contextLength: 512,
        maxOutputTokens: 256,
      );

      expect(trimmed.map((m) => m.id), ['sys', 'last']);
    });

    test('respects maxHistoryMessages cap', () {
      final system = _msg('sys', MessageRole.system, 'Translate EN->IT');
      final messages = <Message>[
        system,
        _msg('u1', MessageRole.user, 'One'),
        _msg('a1', MessageRole.assistant, 'Uno'),
        _msg('u2', MessageRole.user, 'Two'),
        _msg('a2', MessageRole.assistant, 'Due'),
        _msg('u3', MessageRole.user, 'Three'),
        _msg('a3', MessageRole.assistant, 'Tre'),
        _msg('u4', MessageRole.user, 'Four'),
      ];

      final trimmed = trimMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxHistoryMessages: 4,
      );

      // Last 4 non-system messages are [a2, u3, a3, u4]; leading assistant a2
      // is stripped so history starts with a user turn.
      expect(trimmed.map((m) => m.id), ['sys', 'u3', 'a3', 'u4']);
    });

    test('drops orphaned leading tool and assistant messages', () {
      final system = _msg('sys', MessageRole.system, 'Helper');
      final messages = <Message>[
        system,
        _msg('u0', MessageRole.user, 'Old ' * 80),
        _msg(
          'a0',
          MessageRole.assistant,
          '',
          toolCalls: [
            ToolCallData(
              id: 'orphan-call',
              toolName: 'lookup',
              arguments: {'query': 'x' * 80},
            ),
          ],
        ),
        _msg(
          't0',
          MessageRole.tool,
          'tool output ' * 4,
          toolCallId: 'orphan-call',
        ),
        _msg('a1', MessageRole.assistant, 'Earlier reply'),
        _msg('u1', MessageRole.user, 'Follow up'),
        _msg('a2', MessageRole.assistant, 'Sure!'),
        _msg('u2', MessageRole.user, 'Thanks'),
      ];

      final trimmed = trimMessagesToContextWindow(
        messages: messages,
        contextLength: 190,
        maxOutputTokens: 64,
      );

      expect(trimmed.map((m) => m.id), ['sys', 'u1', 'a2', 'u2']);
    });

    test(
      'leaves all messages untouched when slidingWindowEnabled is false',
      () {
        final messages = [
          _msg('sys', MessageRole.system, 'System'),
          _msg('u1', MessageRole.user, 'a' * 2000),
          _msg('a1', MessageRole.assistant, 'b' * 2000),
          _msg('u2', MessageRole.user, 'c' * 2000),
        ];

        final trimmed = trimMessagesToContextWindow(
          messages: messages,
          contextLength: 512,
          slidingWindowEnabled: false,
        );

        expect(trimmed.map((m) => m.id), ['sys', 'u1', 'a1', 'u2']);
      },
    );
  });

  group('estimateToolDefinitionTokens', () {
    test('counts the name, description and schema of every tool', () {
      const tool = ToolDefinition(
        name: 'fetch',
        description: 'Fetch a page.',
        inputSchema: {'type': 'object'},
        providerType: ToolProviderType.builtIn,
      );
      // 'fetch' (5) + 'Fetch a page.' (13) + '{"type":"object"}' (17) = 35
      // -> ceil(35 / 3) + 24 = 36
      expect(estimateToolDefinitionTokens([tool]), 36);
      expect(estimateToolDefinitionTokens([tool, tool]), 72);
      expect(estimateToolDefinitionTokens(const []), 0);
    });
  });

  group('fitMessagesToContextWindow', () {
    // One long page per fetch, as web.fetch returns them.
    final page = 'Lorem ipsum dolor sit amet. ' * 250; // 7000 chars

    test('leaves a conversation that fits unchanged', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'What is the weather?'),
        _calls('a1', ['c1']),
        _result('c1', 'Sunny, 21 degrees.'),
        _msg('a2', MessageRole.assistant, 'Sunny and 21 degrees.'),
        _msg('u2', MessageRole.user, 'And tomorrow?'),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxOutputTokens: 1024,
        extraPromptTokens: 500,
      );

      expect(fit.messages, messages);
      expect(fit.fits, isTrue);
      expect(fit.droppedMessages, 0);
      expect(fit.truncatedToolResults, 0);
    });

    test('drops the oldest whole turns and keeps the latest turn intact', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'First question ' * 20),
        _calls('a1', ['c1']),
        _result('c1', 'First result ' * 20),
        _msg('a1b', MessageRole.assistant, 'First answer ' * 20),
        _msg('u2', MessageRole.user, 'Second question ' * 20),
        _msg('a2', MessageRole.assistant, 'Second answer ' * 20),
        _msg('u3', MessageRole.user, 'Third question'),
        _calls('a3', ['c3']),
        _result('c3', 'Third result'),
        _replySlot(),
      ];
      // Room for the third turn and the second, not for the first as well.
      final secondAndThird = _tokens(messages.sublist(5, 10));
      final contextLength = 14 + secondAndThird + 100 + 200;

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: contextLength,
        maxOutputTokens: 200,
      );

      expect(fit.messages.map((m) => m.id), [
        'sys',
        'u2',
        'a2',
        'u3',
        'a3',
        'result-c3',
        'reply',
      ]);
      expect(fit.fits, isTrue);
      expect(fit.droppedMessages, 4);
      expect(fit.truncatedToolResults, 0);
    });

    test('does not keep a turn older than one it had to drop', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'Short one'),
        _msg('a1', MessageRole.assistant, 'Short answer'),
        _msg('u2', MessageRole.user, 'A very long question. ' * 60),
        _msg('a2', MessageRole.assistant, 'A very long answer. ' * 60),
        _msg('u3', MessageRole.user, 'Latest question'),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 600,
        maxOutputTokens: 100,
      );

      // The first turn would fit, but the chat between it and the latest
      // question is gone.
      expect(fit.messages.map((m) => m.id), ['sys', 'u3']);
    });

    test('keeps the question when the reply slot is the newest message', () {
      // What the chat sends after a turn fetched three pages: the question,
      // the calls, the results, and the empty message for the reply.
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'You are a helpful assistant.'),
        _msg('u1', MessageRole.user, 'What is known about this medication?'),
        _calls('a1', ['c1', 'c2']),
        _result('c1', page),
        _result('c2', page),
        _calls('a2', ['c3', 'c4', 'c5']),
        _result('c3', page),
        _result('c4', 'HTTP 403'),
        _result('c5', page),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxOutputTokens: 4096,
        // Six tool definitions.
        extraPromptTokens: 1200,
      );

      expect(fit.messages.map((m) => m.id), messages.map((m) => m.id));
      expect(fit.messages[1].content, 'What is known about this medication?');
      _expectCallsAndResultsPaired(fit.messages);
      expect(fit.messages.last.id, 'reply');
    });

    test('shortens the long tool results of a turn that is over the budget '
        'alone', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'You are a helpful assistant.'),
        _msg('u0', MessageRole.user, 'Earlier question'),
        _msg('a0', MessageRole.assistant, 'Earlier answer'),
        _msg('u1', MessageRole.user, 'What is known about this medication?'),
        _calls('a1', ['c1', 'c2', 'c3']),
        _result('c1', page),
        _result('c2', 'HTTP 403'),
        _result('c3', page),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxOutputTokens: 1024,
        extraPromptTokens: 1200,
      );
      final byId = {for (final m in fit.messages) m.id: m};

      // The earlier turn went first, then the two pages were cut.
      expect(byId.keys, isNot(contains('u0')));
      expect(fit.droppedMessages, 2);
      expect(fit.truncatedToolResults, 2);
      for (final id in ['result-c1', 'result-c3']) {
        final content = byId[id]!.content;
        expect(content, endsWith(toolResultTruncationMarker));
        expect(content.length, lessThan(page.length));
        expect(page, startsWith(content.split('\n\n').first));
      }
      // Equal results are cut to the same length.
      expect(byId['result-c1']!.content, byId['result-c3']!.content);
      // Nothing else in the turn is touched.
      expect(byId['result-c2']!.content, 'HTTP 403');
      expect(byId['u1']!.content, 'What is known about this medication?');
      expect(byId['a1']!.toolCalls, hasLength(3));
      _expectCallsAndResultsPaired(fit.messages);

      // The request fits with the full room for the reply.
      expect(fit.fits, isTrue);
      expect(fit.promptTokens, lessThanOrEqualTo(4096 - 1024));
      expect(
        fit.promptTokens,
        1200 + _tokens(fit.messages.where((m) => m.id != 'reply')),
      );
      // And the cut is no deeper than it has to be.
      expect(fit.promptTokens, greaterThan(4096 - 1024 - 4));
    });

    test('cuts the longest result first', () {
      final long = 'x' * 6000;
      final medium = 'y' * 1500;
      final messages = <Message>[
        _msg('u1', MessageRole.user, 'Compare the two pages.'),
        _calls('a1', ['c1', 'c2']),
        _result('c1', long),
        _result('c2', medium),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 2048,
        maxOutputTokens: 512,
      );
      final byId = {for (final m in fit.messages) m.id: m};

      expect(fit.fits, isTrue);
      expect(fit.truncatedToolResults, 1);
      expect(byId['result-c1']!.content, endsWith(toolResultTruncationMarker));
      expect(byId['result-c2']!.content, medium);
    });

    test('gives up reply headroom before it gives up on the turn', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u0', MessageRole.user, 'Earlier question'),
        _msg('a0', MessageRole.assistant, 'Earlier answer'),
        // 2100 chars -> 712 tokens. With the full room for a reply (358)
        // there are 652 for the turn; with the least (256) there are 754.
        _msg('u1', MessageRole.user, 'p' * 2100),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 1024,
        maxOutputTokens: 1024,
      );

      expect(fit.messages.map((m) => m.id), ['sys', 'u1', 'reply']);
      expect(fit.messages[1].content, 'p' * 2100);
      expect(fit.fits, isTrue);
      expect(fit.truncatedToolResults, 0);
    });

    test('reports a turn that cannot fit and never an empty conversation', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u0', MessageRole.user, 'Earlier question'),
        _msg('a0', MessageRole.assistant, 'Earlier answer'),
        _msg('u1', MessageRole.user, 'Summarise these pages. ' * 40),
        _calls('a1', ['c1', 'c2', 'c3']),
        _result('c1', page),
        _result('c2', page),
        _result('c3', page),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 1024,
        maxOutputTokens: 512,
        extraPromptTokens: 300,
      );

      expect(fit.fits, isFalse);
      expect(fit.estimatedTokens, greaterThan(1024));
      // The turn is still there, in its shortest form, for the caller to
      // refuse or to send to a server whose context it does not know.
      expect(fit.messages.map((m) => m.id), [
        'sys',
        'u1',
        'a1',
        'result-c1',
        'result-c2',
        'result-c3',
        'reply',
      ]);
      expect(fit.truncatedToolResults, 3);
      _expectCallsAndResultsPaired(fit.messages);
    });

    test('reports a question that is too long for the context', () {
      final fit = fitMessagesToContextWindow(
        messages: [
          _msg('sys', MessageRole.system, 'Helper'),
          _msg('u1', MessageRole.user, 'a' * 5000),
          _replySlot(),
        ],
        contextLength: 512,
        maxOutputTokens: 256,
      );

      expect(fit.fits, isFalse);
      expect(fit.messages.map((m) => m.id), ['sys', 'u1', 'reply']);
      expect(fit.messages[1].content, 'a' * 5000);
    });

    test('never separates a tool call from its results, at any budget', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'First question'),
        _calls('a1', ['c1', 'c2']),
        _result('c1', 'r' * 900),
        _result('c2', 'r' * 300),
        _msg('a1b', MessageRole.assistant, 'First answer'),
        _msg('u2', MessageRole.user, 'Second question'),
        _calls('a2', ['c3']),
        _result('c3', 'r' * 1500),
        _calls('a2b', ['c4']),
        _result('c4', 'r' * 600),
        _msg('a2c', MessageRole.assistant, 'Second answer'),
        _msg('u3', MessageRole.user, 'Third question'),
        _calls('a3', ['c5', 'c6']),
        _result('c5', 'r' * 2400),
        _result('c6', 'r' * 1200),
        _replySlot(),
      ];

      for (var contextLength = 64; contextLength <= 4096; contextLength += 16) {
        for (final maxHistoryMessages in [null, 1, 3, 6]) {
          final fit = fitMessagesToContextWindow(
            messages: messages,
            contextLength: contextLength,
            maxOutputTokens: 256,
            maxHistoryMessages: maxHistoryMessages,
            extraPromptTokens: 40,
          );
          final reason = 'context $contextLength, limit $maxHistoryMessages';
          final sent = fit.messages;

          _expectCallsAndResultsPaired(sent, reason: reason);
          expect(sent.first.id, 'sys', reason: reason);
          expect(sent.last.id, 'reply', reason: reason);
          // The first message of the conversation is a user message, and
          // the latest question is always among them.
          expect(sent[1].role, MessageRole.user, reason: reason);
          expect(sent.map((m) => m.id), contains('u3'), reason: reason);
          // The current turn is whole.
          expect(sent.map((m) => m.id).toList().sublist(sent.length - 5), [
            'u3',
            'a3',
            'result-c5',
            'result-c6',
            'reply',
          ], reason: reason);
          // What is kept is the end of the conversation, in order.
          final ids = messages.map((m) => m.id).toList();
          final keptIds = sent.skip(1).map((m) => m.id).toList();
          expect(
            keptIds,
            ids.sublist(ids.length - keptIds.length),
            reason: reason,
          );
        }
      }
    });

    test('counts the tool definitions against the budget', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'First question ' * 30),
        _msg('a1', MessageRole.assistant, 'First answer ' * 30),
        _msg('u2', MessageRole.user, 'Second question'),
      ];

      List<String> sentWith(int toolTokens) => fitMessagesToContextWindow(
        messages: messages,
        contextLength: 1024,
        maxOutputTokens: 256,
        extraPromptTokens: toolTokens,
      ).messages.map((m) => m.id).toList();

      expect(sentWith(0), ['sys', 'u1', 'a1', 'u2']);
      expect(sentWith(500), ['sys', 'u2']);
    });

    test('a message limit never cuts into the current turn', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'First question'),
        _msg('a1', MessageRole.assistant, 'First answer'),
        _msg('u2', MessageRole.user, 'Second question'),
        _calls('a2', ['c1']),
        _result('c1', 'One'),
        _calls('a2b', ['c2']),
        _result('c2', 'Two'),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxHistoryMessages: 2,
      );

      expect(fit.messages.map((m) => m.id), [
        'sys',
        'u2',
        'a2',
        'result-c1',
        'a2b',
        'result-c2',
        'reply',
      ]);
      expect(fit.fits, isTrue);
    });

    test('does not count the reply slot as a message', () {
      final messages = <Message>[
        _msg('u1', MessageRole.user, 'First question'),
        _msg('a1', MessageRole.assistant, 'First answer'),
        _msg('u2', MessageRole.user, 'Second question'),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
        maxHistoryMessages: 3,
      );

      expect(fit.messages.map((m) => m.id), ['u1', 'a1', 'u2', 'reply']);
    });

    test('keeps a conversation without a user message together', () {
      final messages = <Message>[
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('a1', MessageRole.assistant, 'A note the user wrote as a reply.'),
        _msg('a2', MessageRole.assistant, 'And a second one.'),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
      );

      expect(fit.messages, messages);
      expect(fit.fits, isTrue);
    });

    test('does not cut a tool result inside a character', () {
      // Each emoji is two code units, so every odd cut lands inside one.
      final emoji = '\u{1F600}' * 3000;
      final loneSurrogate = RegExp(
        r'[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]',
      );

      for (var contextLength = 900; contextLength < 930; contextLength++) {
        final fit = fitMessagesToContextWindow(
          messages: [
            _msg('u1', MessageRole.user, 'Read it.'),
            _calls('a1', ['c1']),
            _result('c1', emoji),
          ],
          contextLength: contextLength,
          maxOutputTokens: 128,
        );
        final content = fit.messages.last.content;

        expect(content, endsWith(toolResultTruncationMarker));
        expect(
          loneSurrogate.hasMatch(content),
          isFalse,
          reason: '$contextLength',
        );
      }
    });

    test('leaves everything alone when context shifting is off', () {
      final messages = <Message>[
        _msg('u1', MessageRole.user, 'a' * 9000),
        _calls('a1', ['c1']),
        _result('c1', 'b' * 9000),
        _replySlot(),
      ];

      final fit = fitMessagesToContextWindow(
        messages: messages,
        contextLength: 512,
        slidingWindowEnabled: false,
      );

      expect(fit.messages, messages);
      expect(fit.fits, isTrue);
      expect(fit.truncatedToolResults, 0);
    });
  });

  // These go through the list-only entry point, so they also run against
  // the trimming this replaces. There, the first three fail.
  group('trimMessagesToContextWindow with a reply slot', () {
    final page = 'Lorem ipsum dolor sit amet. ' * 250;

    test('keeps a question that is over the budget', () {
      final trimmed = trimMessagesToContextWindow(
        messages: [
          _msg('sys', MessageRole.system, 'Helper'),
          _msg('u1', MessageRole.user, 'a' * 5000),
          _replySlot(),
        ],
        contextLength: 512,
        maxOutputTokens: 256,
      );

      expect(trimmed.map((m) => m.id), ['sys', 'u1', 'reply']);
    });

    test('keeps the question after tool results that are over the budget', () {
      final trimmed = trimMessagesToContextWindow(
        messages: [
          _msg('sys', MessageRole.system, 'Helper'),
          _msg('u1', MessageRole.user, 'What is known about this medication?'),
          _calls('a1', ['c1', 'c2']),
          _result('c1', page),
          _result('c2', page),
          _replySlot(),
        ],
        contextLength: 4096,
        maxOutputTokens: 4096,
      );

      expect(trimmed.map((m) => m.id), [
        'sys',
        'u1',
        'a1',
        'result-c1',
        'result-c2',
        'reply',
      ]);
    });

    test('keeps a tool result with the call that asked for it', () {
      final trimmed = trimMessagesToContextWindow(
        messages: [
          _msg('sys', MessageRole.system, 'Helper'),
          _msg('u1', MessageRole.user, 'What is known about this medication?'),
          _calls('a1', ['c1']),
          _result('c1', page),
          _calls('a2', ['c2']),
          _result('c2', 'HTTP 403'),
          _replySlot(),
        ],
        contextLength: 2048,
        maxOutputTokens: 512,
      );

      _expectCallsAndResultsPaired(trimmed);
      expect(trimmed.where((m) => m.role == MessageRole.tool), hasLength(2));
      expect(trimmed.map((m) => m.id), contains('u1'));
    });

    test('keeps a conversation that fits', () {
      final messages = [
        _msg('sys', MessageRole.system, 'Helper'),
        _msg('u1', MessageRole.user, 'Hello'),
        _msg('a1', MessageRole.assistant, 'Hi'),
        _msg('u2', MessageRole.user, 'How are you?'),
        _replySlot(),
      ];

      final trimmed = trimMessagesToContextWindow(
        messages: messages,
        contextLength: 4096,
      );

      expect(trimmed, messages);
    });
  });

  // "Recent messages to keep" with a chat that uses tools. Messages are
  // named `u` user, `a` assistant, `tc[k]` assistant message with k tool
  // calls, `t` tool result; the chat ends with the slot the reply is written
  // into, as it does when the app builds a request.
  group('a limit on recent messages', () {
    final system = _msg('sys', MessageRole.system, 'System prompt');
    // "Use server default" on a server that reports 1048576.
    const serverDefault = 1048576;

    Message user(String id, [String content = 'A question']) =>
        _msg(id, MessageRole.user, content);
    Message reply(String id) => _msg(id, MessageRole.assistant, 'An answer');

    /// One round of [count] tool calls and their results.
    List<Message> toolRound(String round, int count) => [
      _msg(
        'tc[$count]',
        MessageRole.assistant,
        '',
        toolCalls: [
          for (var i = 0; i < count; i++)
            ToolCallData(
              id: '$round-$i',
              toolName: 'fetch',
              arguments: {'page': i},
            ),
        ],
      ),
      for (var i = 0; i < count; i++)
        _msg('t', MessageRole.tool, 'Result $i', toolCallId: '$round-$i'),
    ];

    /// What goes out after the system prompt; the chat services leave the
    /// reply slot out of the request.
    String sent(
      List<Message> chat, {
      int? limit,
      int contextLength = serverDefault,
    }) {
      final fit = fitMessagesToContextWindow(
        messages: [system, ...chat],
        contextLength: contextLength,
        maxHistoryMessages: limit,
      );
      expect(fit.fits, isTrue);
      expect(fit.messages.first.id, 'sys');
      _expectCallsAndResultsPaired(fit.messages);
      return fit.messages
          .where((m) => m.role != MessageRole.system && m.id != 'reply')
          .map((m) => m.id)
          .join(' ');
    }

    test('without tools, 4 keeps the exchange before the new message', () {
      final chat = [
        user('u1'),
        reply('a1'),
        user('u2'),
        reply('a2'),
        user('u3'),
        _replySlot(),
      ];
      expect(sent(chat, limit: 4), 'u2 a2 u3');
    });

    final afterAToolTurn = [
      user('u1'),
      ...toolRound('r1', 1),
      ...toolRound('r2', 2),
      reply('a1'),
      user('u2'),
      _replySlot(),
    ];

    test('a turn that used tools counts as a question and a reply', () {
      // Stored as seven messages, and still the one exchange before u2.
      const whole = 'u1 tc[1] t tc[2] t t a1 u2';
      expect(sent(afterAToolTurn, limit: 4), whole);
      expect(sent(afterAToolTurn, limit: 8), whole);
      expect(sent(afterAToolTurn), whole);
    });

    test('a turn of 4 rounds with 3 calls each stays under 12', () {
      final chat = [
        user('u1'),
        for (var round = 1; round <= 4; round++) ...toolRound('r$round', 3),
        reply('a1'),
        user('u2'),
        _replySlot(),
      ];
      expect(
        sent(chat, limit: 12),
        'u1 ${List.filled(4, 'tc[3] t t t').join(' ')} a1 u2',
      );
    });

    test('a tool follow-up keeps its question and the exchange before', () {
      for (final calls in [2, 3]) {
        final chat = [
          user('u0'),
          reply('a0'),
          user('u1'),
          ...toolRound('r1', calls),
          _replySlot(),
        ];
        expect(
          sent(chat, limit: 4),
          'u0 a0 u1 tc[$calls] ${List.filled(calls, 't').join(' ')}',
        );
      }
    });

    test('still limits the history, in whole turns', () {
      final chat = [
        user('u1'),
        ...toolRound('r1', 1),
        reply('a1'),
        user('u2'),
        ...toolRound('r2', 1),
        reply('a2'),
        user('u3'),
        ...toolRound('r3', 1),
        reply('a3'),
        user('u4'),
        _replySlot(),
      ];
      // The new message, and room for one exchange before it.
      expect(sent(chat, limit: 4), 'u3 tc[1] t a3 u4');
      // The new message and three exchanges would be seven.
      expect(sent(chat, limit: 6), 'u2 tc[1] t a2 u3 tc[1] t a3 u4');
      expect(
        sent(chat, limit: 8),
        'u1 tc[1] t a1 u2 tc[1] t a2 u3 tc[1] t a3 u4',
      );
      // No room for an exchange: the new message alone.
      expect(sent(chat, limit: 2), 'u4');
    });

    test('keeps the same history through a turn, round after round', () {
      final history = [user('u1'), reply('a1'), user('u2'), reply('a2')];
      final turn = <Message>[user('u3')];
      expect(sent([...history, ...turn, _replySlot()], limit: 4), 'u2 a2 u3');

      turn.addAll(toolRound('r1', 2));
      expect(
        sent([...history, ...turn, _replySlot()], limit: 4),
        'u2 a2 u3 tc[2] t t',
      );

      turn.addAll(toolRound('r2', 3));
      expect(
        sent([...history, ...turn, _replySlot()], limit: 4),
        'u2 a2 u3 tc[2] t t tc[3] t t t',
      );
    });

    test('a new message over the budget is kept and reported, with or '
        'without the reply slot', () {
      // ceil(50100 / 3) + 12 = 16712 estimated tokens, over a 16384 context.
      final longMessage = user('u_long', 'x' * 50100);
      final chat = [
        user('u1'),
        reply('a1'),
        user('u2'),
        reply('a2'),
        longMessage,
      ];

      for (final messages in [
        [system, ...chat, _replySlot()],
        [system, ...chat],
      ]) {
        final fit = fitMessagesToContextWindow(
          messages: messages,
          contextLength: 16384,
        );
        expect(fit.fits, isFalse);
        expect(fit.messages.where((m) => m.id != 'reply').map((m) => m.id), [
          'sys',
          'u_long',
        ]);
      }
    });
  });

  group('AppSettings context shifting persistence', () {
    test('round-trips contextSlidingEnabled and contextHistoryLimit', () {
      final initial = AppSettings();
      expect(initial.contextSlidingEnabled, isTrue);
      expect(initial.contextHistoryLimit, isNull);

      final updated = initial.copyWith(
        contextSlidingEnabled: false,
        contextHistoryLimit: 8,
      );
      final restored = AppSettings.fromJson(updated.toJson());
      expect(restored.contextSlidingEnabled, isFalse);
      expect(restored.contextHistoryLimit, 8);

      final cleared = restored.copyWith(contextHistoryLimit: null);
      expect(cleared.contextHistoryLimit, isNull);
    });
  });
}
