import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/features/chat/utils/context_length_resolver.dart';
import 'package:localmind/features/models/data/models/model_info.dart';

ModelInfo _model(String id, {int? contextLength, bool image = false}) =>
    ModelInfo(
      id: id,
      name: id,
      contextLength: contextLength,
      serverType: ServerType.openAICompatible,
      serverId: 'server',
      isImageGeneration: image,
    );

void main() {
  group('listedModelForRequest', () {
    test('is the only model a server lists when none was picked', () {
      final only = _model('only', contextLength: 1048576);

      expect(listedModelForRequest([only], null), same(only));
      // "default" is what a request carries when no model was picked.
      expect(listedModelForRequest([only], 'default'), same(only));
    });

    test('is the listed model with the request id', () {
      final a = _model('a', contextLength: 8192);
      final b = _model('b', contextLength: 32768);

      expect(listedModelForRequest([a, b], 'b'), same(b));
    });

    test('is unknown when several are listed and none has the id', () {
      final models = [_model('a'), _model('b')];

      expect(listedModelForRequest(models, null), isNull);
      expect(listedModelForRequest(models, 'default'), isNull);
    });

    test('does not count image models', () {
      final chat = _model('chat', contextLength: 16384);
      final models = [chat, _model('painter', image: true)];

      expect(listedModelForRequest(models, null), same(chat));
      expect(listedModelForRequest(models, 'painter'), same(chat));
      expect(listedModelForRequest([_model('p', image: true)], null), isNull);
    });

    test('is unknown for an empty list', () {
      expect(listedModelForRequest(const [], 'default'), isNull);
    });
  });

  group('resolveContextLength', () {
    test('uses what the server reported when the user set nothing', () {
      final resolved = resolveContextLength(
        configured: 4096,
        configuredByUser: false,
        reported: 1048576,
      );

      expect(resolved.tokens, 1048576);
      expect(resolved.source, ContextLengthSource.reported);
      expect(resolved.isAssumed, isFalse);
    });

    test('falls back to the app default and says so', () {
      for (final reported in [null, 0, -1]) {
        final resolved = resolveContextLength(
          configured: 4096,
          configuredByUser: false,
          reported: reported,
        );

        expect(resolved.tokens, 4096, reason: '$reported');
        expect(resolved.source, ContextLengthSource.assumed);
        expect(resolved.isAssumed, isTrue);
      }
    });

    test('a length the user set wins over the reported one', () {
      final resolved = resolveContextLength(
        configured: 8192,
        configuredByUser: true,
        reported: 1048576,
      );

      expect(resolved.tokens, 8192);
      expect(resolved.source, ContextLengthSource.chosen);
    });

    test('a length set for the chat wins over both', () {
      final resolved = resolveContextLength(
        configured: 8192,
        configuredByUser: true,
        chatOverride: 2048,
        reported: 1048576,
      );

      expect(resolved.tokens, 2048);
      expect(resolved.source, ContextLengthSource.chosen);
    });

    test('an on-device model is never a guess and keeps its limit', () {
      final byDefault = resolveContextLength(
        configured: 4096,
        configuredByUser: false,
        onDevice: true,
        onDeviceLimit: 2048,
      );
      expect(byDefault.tokens, 2048);
      expect(byDefault.isAssumed, isFalse);

      final chosen = resolveContextLength(
        configured: 32768,
        configuredByUser: true,
        onDevice: true,
        onDeviceLimit: 8192,
      );
      expect(chosen.tokens, 8192);
      expect(chosen.source, ContextLengthSource.chosen);
    });
  });
}
