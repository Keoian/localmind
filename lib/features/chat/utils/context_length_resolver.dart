import '../../models/data/models/model_info.dart';

/// Where the context length a chat is budgeted with came from.
enum ContextLengthSource {
  /// The user set it, for the app or for this chat.
  chosen,

  /// The server reported it for the model, or the app runs the model itself.
  reported,

  /// Nothing was set and nothing was reported: the app's own default.
  assumed,
}

/// A context length and how much it can be trusted.
class ResolvedContextLength {
  const ResolvedContextLength(this.tokens, this.source);

  final int tokens;
  final ContextLengthSource source;

  /// True when the length is only the app's default, so the real one may be
  /// larger or smaller.
  bool get isAssumed => source == ContextLengthSource.assumed;
}

/// The entry of [models] that serves a chat request for [requestModelId]:
/// the model with that id, or else the only chat model the server lists.
///
/// Null when the server lists several chat models and none has the id. The
/// server then picks one itself, and the app cannot know which.
ModelInfo? listedModelForRequest(
  Iterable<ModelInfo> models,
  String? requestModelId,
) {
  final chatModels = models.where((model) => !model.isImageGeneration).toList();
  if (requestModelId != null) {
    for (final model in chatModels) {
      if (model.id == requestModelId) return model;
    }
  }
  return chatModels.length == 1 ? chatModels.single : null;
}

/// The context length to budget a chat with.
///
/// A length set for the chat ([chatOverride]) wins, then one the user set
/// for the app ([configured] with [configuredByUser]), then the one the
/// server [reported] for the model. Only when none of them exists is
/// [configured], the app's default, used, and the result says so.
///
/// [onDevice] is for a model the app runs itself: it loads the model with
/// the length it budgets, so that length is never a guess. [onDeviceLimit]
/// is the most such a model supports.
ResolvedContextLength resolveContextLength({
  required int configured,
  required bool configuredByUser,
  int? chatOverride,
  int? reported,
  bool onDevice = false,
  int? onDeviceLimit,
}) {
  var tokens = configured;
  var source = configuredByUser
      ? ContextLengthSource.chosen
      : ContextLengthSource.assumed;

  if (chatOverride != null) {
    tokens = chatOverride;
    source = ContextLengthSource.chosen;
  } else if (!configuredByUser && reported != null && reported > 0) {
    tokens = reported;
    source = ContextLengthSource.reported;
  }

  if (onDevice && source == ContextLengthSource.assumed) {
    source = ContextLengthSource.reported;
  }
  if (onDeviceLimit != null && onDeviceLimit > 0 && tokens > onDeviceLimit) {
    tokens = onDeviceLimit;
  }
  return ResolvedContextLength(tokens, source);
}
