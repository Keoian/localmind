import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/core/providers/app_providers.dart';
import 'package:localmind/core/providers/storage_providers.dart';
import 'package:localmind/features/models/data/models/model_family.dart';
import 'package:localmind/features/models/data/models/model_info.dart';
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/data/server_api_service.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

// NVIDIA Nemotron Labs Dory 2.0 on an OpenAI-compatible server: knowing the
// model, what the model list makes of it, and its settings.

void main() {
  group('isDory2Model', () {
    test('knows the names the model is served under', () {
      for (final id in [
        'nvidia/NVIDIA-Nemotron-Labs-Dory2.0-4B-BF16',
        'NVIDIA-Nemotron-Labs-Dory2.0-4B-BF16.gguf',
        r'C:\models\Nemotron-Labs-Dory2.0-4B-Q4_K_M.gguf',
        'nemotron-labs-dory-2.0-4b',
        'Dory 2.0',
        'dory_2',
        'GZ-Dory2-4B-GGUF',
        // The alias NVIDIA's llama.cpp instructions start the server with.
        'dory',
        ' Dory ',
      ]) {
        expect(isDory2Model(id), isTrue, reason: id);
      }
    });

    test('leaves other models alone', () {
      for (final id in [
        'nvidia/NVIDIA-Nemotron-Labs-Dory1.0-4B-BF16',
        // An older, unrelated family of Mistral fine-tunes.
        'mistral-doryV2-12b',
        'dory20',
        'hickory-dory-3b',
        'qwen3.5-9b',
        'default',
        '',
      ]) {
        expect(isDory2Model(id), isFalse, reason: id);
      }
    });

    test('goes by the display name and the architecture too', () {
      expect(isDory2Model('model-a', name: 'Dory2.0 4B'), isTrue);
      expect(isDory2Model('model-a', architecture: 'dory2'), isTrue);
      expect(isDory2Model('model-a', name: 'Model A'), isFalse);
      expect(isDory2Model('model-a', architecture: 'qwen35'), isFalse);
    });
  });

  test('a loop count is a whole number from 1 to 4', () {
    expect([1, 2, 3, 4, 2.0].map(dory2LoopsFrom), [1, 2, 3, 4, 2]);
    expect([0, 5, -1, 2.5, '2', null].map(dory2LoopsFrom), everyElement(null));
  });

  group('ModelInfo.isDory2', () {
    ModelInfo model(ServerType type) => ModelInfo(
      id: 'nvidia/NVIDIA-Nemotron-Labs-Dory2.0-4B-BF16',
      name: 'Dory2.0',
      serverType: type,
      serverId: 'server',
    );

    test('holds on an OpenAI-compatible server only', () {
      expect(model(ServerType.openAICompatible).isDory2, isTrue);
      // These describe a model's reasoning themselves.
      expect(model(ServerType.lmStudio).isDory2, isFalse);
      expect(model(ServerType.ollama).isDory2, isFalse);
      expect(model(ServerType.openRouter).isDory2, isFalse);
    });
  });

  group('the model list of an OpenAI-compatible server', () {
    Future<List<ModelInfo>> list(dynamic body) {
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) => handler.resolve(
              Response(requestOptions: options, statusCode: 200, data: body),
            ),
          ),
        );
      return ServerApiService(dio).fetchModels(_server);
    }

    test('gives Dory 2.0 a thinking switch, as llama.cpp lists it', () async {
      // llama.cpp lists every model with `capabilities: ["completion"]`.
      final models = await list({
        'object': 'list',
        'models': [
          {
            'name': 'dory',
            'model': 'dory',
            'capabilities': ['completion'],
          },
        ],
        'data': [
          {
            'id': 'dory',
            'object': 'model',
            'meta': {'n_ctx': 32768, 'n_ctx_train': 262144},
          },
        ],
      });

      final dory = models.single;
      expect(dory.isDory2, isTrue);
      expect(dory.supportsReasoning, isTrue);
      expect(dory.supportedReasoningEfforts, ['off', 'on']);
      expect(dory.defaultReasoningEffort, 'on');
      expect(dory.reasoningMandatory, isFalse);
      expect(dory.contextLength, 32768);
    });

    test('gives Dory 2.0 a thinking switch, as vLLM lists it', () async {
      final models = await list({
        'object': 'list',
        'data': [
          {
            'id': 'nvidia/NVIDIA-Nemotron-Labs-Dory2.0-4B-BF16',
            'object': 'model',
            'max_model_len': 262144,
          },
          {'id': 'mistral-doryV2-12b', 'object': 'model'},
          {'id': 'meta-llama/Llama-3.1-8B-Instruct', 'object': 'model'},
        ],
      });

      expect(models.map((m) => m.supportsReasoning), [true, false, false]);
      expect(models.first.supportedReasoningEfforts, ['off', 'on']);
      expect(models.first.contextLength, 262144);
      expect(models[1].isDory2, isFalse);
    });

    test('keeps what a server says itself about the model', () async {
      final models = await list({
        'object': 'list',
        'data': [
          {
            'id': 'dory2.0-4b',
            'object': 'model',
            'capabilities': {
              'reasoning': {
                'allowed_options': ['low', 'high'],
                'default': 'low',
              },
            },
          },
        ],
      });

      expect(models.single.supportsReasoning, isTrue);
      expect(models.single.supportedReasoningEfforts, ['low', 'high']);
      expect(models.single.defaultReasoningEffort, 'low');
      expect(models.single.reasoningMandatory, isTrue);
    });
  });

  group('AppSettings', () {
    test('keeps the loop counts and what the user chose', () {
      final settings = AppSettings().copyWith(
        modelRecurrentLoops: {'server::dory': 3},
        temperatureChosen: true,
      );

      final restored = AppSettings.fromMap(settings.toMap());

      expect(restored.recurrentLoopsForModel('server', 'dory'), 3);
      expect(restored.recurrentLoopsForModel('server', 'other'), isNull);
      expect(restored.temperatureChosen, isTrue);
      expect(restored.topPChosen, isFalse);
    });

    test('drops a stored loop count that is not one', () {
      final restored = AppSettings.fromMap({
        'modelRecurrentLoops': {'a::m': 9, 'b::m': 2, 'c::m': 'two'},
      });

      expect(restored.modelRecurrentLoops, {'b::m': 2});
    });

    test('takes a default that differs from the app default as the '
        "user's own, for settings saved before the flags", () {
      expect(AppSettings().hasOwnTemperature, isFalse);
      expect(AppSettings().hasOwnTopP, isFalse);
      expect(AppSettings(temperature: 0.2).hasOwnTemperature, isTrue);
      expect(AppSettings(topP: 0.5).hasOwnTopP, isTrue);
      // Set back to the app's value on purpose.
      expect(AppSettings(temperatureChosen: true).hasOwnTemperature, isTrue);
    });
  });

  group('SettingsNotifier', () {
    late ProviderContainer container;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      container = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
      );
      addTearDown(container.dispose);
    });

    SettingsNotifier notifier() => container.read(settingsProvider.notifier);
    AppSettings settings() => container.read(settingsProvider);

    test('sets and removes the loop count of a model', () {
      notifier().setModelRecurrentLoops('server', 'dory', 4);
      expect(settings().recurrentLoopsForModel('server', 'dory'), 4);

      notifier().setModelRecurrentLoops('server', 'dory', 7);
      expect(settings().recurrentLoopsForModel('server', 'dory'), isNull);

      notifier().setModelRecurrentLoops('server', 'dory', 2);
      notifier().setModelRecurrentLoops('server', 'dory', null);
      expect(settings().modelRecurrentLoops, isEmpty);
    });

    test('forgets the loop counts of a server that is deleted', () {
      notifier().setModelRecurrentLoops('one', 'dory', 2);
      notifier().setModelRecurrentLoops('two', 'dory', 3);

      notifier().forgetServerModelRecurrentLoops('one');

      expect(settings().modelRecurrentLoops, {'two::dory': 3});
    });

    test('remembers that the user set the sampling defaults', () {
      expect(settings().hasOwnTemperature, isFalse);

      notifier().setTemperature(0.7);
      expect(settings().hasOwnTemperature, isTrue);
      expect(settings().hasOwnTopP, isFalse);

      notifier().setTopP(0.9);
      expect(settings().hasOwnTopP, isTrue);
    });
  });
}

final _server = Server(
  id: 'server',
  name: 'Server',
  type: ServerType.openAICompatible,
  host: 'localhost',
  port: 8080,
  createdAt: DateTime.utc(2026, 12, 30),
  lastConnectedAt: DateTime.utc(2026, 12, 30),
);
