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
import 'package:localmind/features/chat/providers/chat_mcp_providers.dart';
import 'package:localmind/features/chat/providers/chat_notifier.dart';
import 'package:localmind/features/chat/providers/chat_params_providers.dart';
import 'package:localmind/features/chat/providers/chat_reasoning_providers.dart';
import 'package:localmind/features/chat/providers/chat_service_providers.dart';
import 'package:localmind/features/chat/providers/model_selection_providers.dart';
import 'package:localmind/features/conversations/data/models/conversation.dart';
import 'package:localmind/features/conversations/providers/conversation_providers.dart'
    as conv;
import 'package:localmind/features/models/data/models/model_info.dart';
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/providers/server_providers.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import 'package:localmind/features/voice_mode/providers/voice_mode_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// NVIDIA Nemotron Labs Dory 2.0 on an OpenAI-compatible server: what a
// request carries for its thinking switch, its loop count and its sampling.
// The request bodies are read off the HTTP layer, the only part replaced.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OpenAICompatibleChatService', () {
    Future<Map<String, dynamic>> bodyFor(ChatParameters params) async {
      final http = _RecordingHttp();
      final service = OpenAICompatibleChatService(
        Dio()..httpClientAdapter = http,
      );
      await service
          .sendMessage(
            server: _server,
            modelId: _dory.id,
            messages: [_userMessage('Hello')],
            params: params,
          )
          .drain<void>();
      return http.bodies.single;
    }

    const base = ChatParameters(
      temperature: 1.0,
      topP: 0.95,
      maxTokens: 2048,
      contextLength: 32768,
    );

    test('switches thinking off through the chat template', () async {
      final body = await bodyFor(
        base.copyWith(thinkingByChatTemplate: true, reasoningEnabled: false),
      );

      expect(body['chat_template_kwargs'], {'enable_thinking': false});
      expect(body.containsKey('reasoning_effort'), isFalse);
      expect(body.containsKey('vllm_xargs'), isFalse);
    });

    test('says so when thinking is on, and sends no effort', () async {
      final body = await bodyFor(
        base.copyWith(
          thinkingByChatTemplate: true,
          reasoningEnabled: true,
          reasoningEffort: ReasoningEffort.high,
        ),
      );

      expect(body['chat_template_kwargs'], {'enable_thinking': true});
      expect(body.containsKey('reasoning_effort'), isFalse);
    });

    test('sends a chosen loop count the way vLLM takes it', () async {
      final body = await bodyFor(
        base.copyWith(
          thinkingByChatTemplate: true,
          reasoningEnabled: true,
          recurrentLoops: 3,
        ),
      );

      expect(body['vllm_xargs'], {'num_loops': 3});
    });

    test('keeps the standard fields for every other model', () async {
      final off = await bodyFor(base.copyWith(reasoningEnabled: false));
      expect(off['reasoning_effort'], 'none');
      expect(off.containsKey('chat_template_kwargs'), isFalse);
      expect(off.containsKey('vllm_xargs'), isFalse);

      final plain = await bodyFor(base);
      expect(plain.containsKey('reasoning_effort'), isFalse);
      expect(plain.containsKey('chat_template_kwargs'), isFalse);
      expect(plain.containsKey('vllm_xargs'), isFalse);
    });
  });

  group('chatParamsProvider', () {
    ProviderContainer container({
      ModelInfo? model,
      AppSettings? settings,
      Conversation? conversation,
    }) {
      final container = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(
            () => _SettingsNotifier(settings ?? AppSettings()),
          ),
          activeServerProvider.overrideWith(_ServerNotifier.new),
          selectedModelProvider.overrideWith(
            () => _SelectedModelNotifier(model ?? _dory),
          ),
          conv.activeConversationProvider.overrideWith(
            () => _ActiveConversationNotifier(conversation),
          ),
          activeModelContextLengthProvider.overrideWith((ref) async => 32768),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('gives Dory 2.0 its switch, its loops and its sampling', () {
      final c = container(
        settings: AppSettings(modelRecurrentLoops: {'server::dory': 2}),
      );

      final params = c.read(chatParamsProvider);

      expect(params.thinkingByChatTemplate, isTrue);
      expect(params.reasoningEnabled, isTrue);
      expect(params.recurrentLoops, 2);
      expect(params.temperature, 1.0);
      expect(params.topP, 0.95);
    });

    test('answers a server that lists efforts of its own in those', () {
      final params = container(
        model: ModelInfo(
          id: 'dory2.0-4b',
          name: 'Dory2.0 4B',
          serverType: ServerType.openAICompatible,
          serverId: 'server',
          supportsReasoning: true,
          supportedReasoningEfforts: const ['low', 'high'],
          defaultReasoningEffort: 'low',
        ),
      ).read(chatParamsProvider);

      expect(params.thinkingByChatTemplate, isFalse);
      expect(params.reasoningEffort, ReasoningEffort.low);
    });

    test('leaves the loop count to the server until one is chosen', () {
      expect(container().read(chatParamsProvider).recurrentLoops, isNull);
    });

    test('follows the thinking switch', () {
      final c = container();
      c.read(chatReasoningConfigProvider.notifier).setEnabled(false);

      expect(c.read(chatParamsProvider).reasoningEnabled, isFalse);
    });

    test("uses the user's own sampling once they set it", () {
      expect(
        container(
          settings: AppSettings(temperature: 0.3),
        ).read(chatParamsProvider).temperature,
        0.3,
      );
      // Chosen, though it is the app's default value.
      final chosen = container(
        settings: AppSettings(temperatureChosen: true, topPChosen: true),
      ).read(chatParamsProvider);
      expect(chosen.temperature, 0.7);
      expect(chosen.topP, 0.9);
      // One of the two set: the other still comes from the model.
      final mixed = container(
        settings: AppSettings(topP: 0.5),
      ).read(chatParamsProvider);
      expect(mixed.temperature, 1.0);
      expect(mixed.topP, 0.5);
    });

    test("puts a chat's own sampling first", () {
      final params = container(
        conversation: Conversation(
          id: 'chat',
          title: 'Chat',
          createdAt: DateTime.utc(2026, 12, 30),
          updatedAt: DateTime.utc(2026, 12, 30),
          temperature: 0.2,
        ),
      ).read(chatParamsProvider);

      expect(params.temperature, 0.2);
      expect(params.topP, 0.95);
    });

    test('changes nothing for another model', () {
      final params = container(
        model: ModelInfo(
          id: 'qwen3.5-9b',
          name: 'Qwen3.5 9B',
          serverType: ServerType.openAICompatible,
          serverId: 'server',
        ),
        settings: AppSettings(modelRecurrentLoops: {'server::qwen3.5-9b': 2}),
      ).read(chatParamsProvider);

      expect(params.thinkingByChatTemplate, isFalse);
      expect(params.recurrentLoops, isNull);
      expect(params.reasoningEnabled, isNull);
      expect(params.temperature, 0.7);
      expect(params.topP, 0.9);
    });
  });

  group('a chat with Dory 2.0', () {
    late _RecordingHttp http;
    late ProviderContainer container;
    late _TestChatNotifier notifier;

    Future<void> start({AppSettings? settings}) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      http = _RecordingHttp();
      final chatService = OpenAICompatibleChatService(
        Dio()..httpClientAdapter = http,
      );
      container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          settingsProvider.overrideWith(
            () => _SettingsNotifier(
              settings ??
                  AppSettings(
                    mcpEnabled: false,
                    newChatMcpEnabled: false,
                    resumeLastChat: false,
                    autoGenerateTitle: false,
                    smartReplyEnabled: false,
                  ),
            ),
          ),
          activeServerProvider.overrideWith(_ServerNotifier.new),
          selectedModelProvider.overrideWith(
            () => _SelectedModelNotifier(_dory),
          ),
          activeModelContextLengthProvider.overrideWith((ref) async => 32768),
          chatProvider.overrideWith(_TestChatNotifier.new),
          chatServiceProvider.overrideWithValue(chatService),
          chatServiceFactoryProvider.overrideWithValue((_) => chatService),
          chatMcpConfigProvider.overrideWith(_McpNotifier.new),
          chatBackgroundServiceProvider.overrideWithValue(
            _NoBackgroundService(),
          ),
          voiceModeProvider.overrideWith(_IdleVoiceModeNotifier.new),
          conv.conversationsProvider.overrideWith(_ConversationsNotifier.new),
        ],
      );
      addTearDown(container.dispose);
      await container.read(conv.conversationsProvider.future);
      notifier = container.read(chatProvider.notifier) as _TestChatNotifier;
      await notifier.loadConversation(_conversation);
    }

    Future<Map<String, dynamic>> send(String message) async {
      final before = http.bodies.length;
      await notifier.sendMessage(message);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (http.bodies.length == before ||
          container.read(chatProvider).isStreaming) {
        if (DateTime.now().isAfter(deadline)) fail('no reply to "$message"');
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      return http.bodies[before];
    }

    test('sends its sampling, and thinking on, with the model id', () async {
      await start();

      final body = await send('Hello');

      expect(body['model'], _dory.id);
      expect(body['temperature'], 1.0);
      expect(body['top_p'], 0.95);
      expect(body['chat_template_kwargs'], {'enable_thinking': true});
      expect(body.containsKey('reasoning_effort'), isFalse);
      expect(body.containsKey('vllm_xargs'), isFalse);
    });

    test('with thinking off, says so in the request and not in the '
        'prompt', () async {
      await start();
      container.read(chatReasoningConfigProvider.notifier).setEnabled(false);

      final body = await send('Hello');

      expect(body['chat_template_kwargs'], {'enable_thinking': false});
      expect(body.containsKey('reasoning_effort'), isFalse);
      // `/no_think` is for models that read it in the prompt. Dory does
      // not, and there it would only be stray text.
      expect(jsonEncode(body['messages']), isNot(contains('no_think')));
    });

    test('sends the loop count chosen for the model', () async {
      await start(
        settings: AppSettings(
          mcpEnabled: false,
          newChatMcpEnabled: false,
          resumeLastChat: false,
          autoGenerateTitle: false,
          smartReplyEnabled: false,
          modelRecurrentLoops: {'server::dory': 4},
        ),
      );

      final body = await send('Hello');

      expect(body['vllm_xargs'], {'num_loops': 4});
    });
  });
}

final _server = Server(
  id: 'server',
  name: 'Server',
  type: ServerType.openAICompatible,
  host: '127.0.0.1',
  port: 8080,
  createdAt: DateTime.utc(2026, 12, 30),
  lastConnectedAt: DateTime.utc(2026, 12, 30),
  status: ConnectionStatus.connected,
);

/// Dory 2.0 as the model list gives it, under the alias NVIDIA's llama.cpp
/// instructions use.
final _dory = ModelInfo(
  id: 'dory',
  name: 'Dory',
  serverType: ServerType.openAICompatible,
  serverId: 'server',
  supportsReasoning: true,
  supportedReasoningEfforts: const ['off', 'on'],
  defaultReasoningEffort: 'on',
);

final _conversation = Conversation(
  id: 'conversation',
  title: 'Chat',
  createdAt: DateTime.utc(2026, 12, 30),
  updatedAt: DateTime.utc(2026, 12, 30),
);

Message _userMessage(String content) => Message(
  id: 'message',
  conversationId: 'conversation',
  role: MessageRole.user,
  content: content,
  createdAt: DateTime.utc(2026, 12, 30),
);

/// Records the body of every chat request and answers each with one word.
class _RecordingHttp implements HttpClientAdapter {
  final bodies = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    bodies.add(jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>);
    String chunk(Map<String, dynamic> delta, String? finish) =>
        'data: ${jsonEncode({
          'id': 'chatcmpl-test',
          'object': 'chat.completion.chunk',
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': finish},
          ],
        })}\n\n';
    return ResponseBody.fromString(
      '${chunk({'role': 'assistant', 'content': 'Hi'}, null)}'
      '${chunk({}, 'stop')}'
      'data: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _TestChatNotifier extends ChatNotifier {
  @override
  void enqueueCheckpoint(Message message) {}

  @override
  Future<void> flushCheckpoints() async {}

  @override
  ChatState build() => const ChatState();

  @override
  Future<List<Message>> loadConversationMessages(String conversationId) async =>
      const [];

  @override
  Future<void> persistMessage(Message message) async {}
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

class _ActiveConversationNotifier extends conv.ActiveConversationNotifier {
  _ActiveConversationNotifier(this._conversation);

  final Conversation? _conversation;

  @override
  Conversation? build() => _conversation;
}

class _SettingsNotifier extends SettingsNotifier {
  _SettingsNotifier(this._initial);

  final AppSettings _initial;

  @override
  AppSettings build() => _initial;
}

class _ServerNotifier extends ActiveServerNotifier {
  @override
  Server? build() => _server;
}

class _SelectedModelNotifier extends SelectedModelNotifier {
  _SelectedModelNotifier(this._model);

  final ModelInfo? _model;

  @override
  ModelInfo? build() => _model;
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

class _IdleVoiceModeNotifier extends VoiceModeNotifier {
  @override
  VoiceModeState build() => const VoiceModeState();
}
