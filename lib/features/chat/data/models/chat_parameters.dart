import '../../../../core/constants/app_constants.dart';
import '../../providers/chat_reasoning_providers.dart';

class ChatParameters {
  static const Object _unset = Object();

  final double temperature;
  final double topP;
  final int maxTokens;
  final int contextLength;

  /// Whether [contextLength] was chosen by the user (globally or per chat).
  /// When false it is only a local estimate for history truncation, and
  /// servers that manage context themselves must not receive it.
  final bool contextLengthExplicit;

  /// Whether [contextLength] is only the app's default: the user set none
  /// and the server reported none for the model. The real context may then
  /// be larger or smaller, so the length is a guide and not a hard limit.
  final bool contextLengthAssumed;
  final bool contextSlidingEnabled;
  final int? contextHistoryLimit;
  final String? systemPrompt;
  final int? topK;
  final double? minP;
  final double? repeatPenalty;

  /// When false, remote chat services omit the field from the request body.
  /// Local runtimes always use the value.
  final bool sendTemperature;
  final bool sendTopP;

  /// When false, remote chat services omit the reply token limit so the server
  /// or model decides when to stop, and on-device runtimes use the full context.
  final bool sendMaxTokens;

  /// Null when the active model doesn't support reasoning (no reasoning
  /// control fields should be sent); otherwise reflects the Think toggle.
  final bool? reasoningEnabled;
  final ReasoningEffort reasoningEffort;

  /// Raw reasoning `allowed_options` for the active model (e.g. LM Studio
  /// `["low","medium","high","xhigh"]`, `["off","on"]`; Ollama binary
  /// `["off","on"]` or GPT-OSS `["low","medium","high"]`). Null when unknown
  /// (legacy servers) or for providers without per-model options. Lets
  /// [LMStudioChatService] and Ollama send exactly what the server advertises
  /// and omit the key when `off` isn't allowed instead of triggering HTTP 400.
  final List<String>? reasoningAllowedOptions;

  /// Raw reasoning default for the active model. Used as a tie-breaker when
  /// snapping efforts.
  final String? reasoningDefaultOption;

  /// Whether an OpenAI-compatible server is told to think or not through
  /// the model's chat template (`chat_template_kwargs.enable_thinking`)
  /// instead of `reasoning_effort`. Dory 2.0 is switched that way on vLLM
  /// and llama.cpp.
  final bool thinkingByChatTemplate;

  /// How many times Dory 2.0 runs its shared block of layers for a token,
  /// 1 to 4, or null to leave it to the server. vLLM takes it with each
  /// request; llama.cpp sets it when the server starts and ignores it here.
  final int? recurrentLoops;

  const ChatParameters({
    required this.temperature,
    required this.topP,
    required this.maxTokens,
    required this.contextLength,
    this.contextLengthExplicit = true,
    this.contextLengthAssumed = false,
    this.contextSlidingEnabled = true,
    this.contextHistoryLimit,
    this.systemPrompt,
    this.topK,
    this.minP,
    this.repeatPenalty,
    this.sendTemperature = true,
    this.sendTopP = true,
    this.sendMaxTokens = true,
    this.reasoningEnabled,
    this.reasoningEffort = ReasoningEffort.low,
    this.reasoningAllowedOptions,
    this.reasoningDefaultOption,
    this.thinkingByChatTemplate = false,
    this.recurrentLoops,
  });

  factory ChatParameters.defaults() => const ChatParameters(
    temperature: AppConstants.defaultTemperature,
    topP: AppConstants.defaultTopP,
    maxTokens: AppConstants.defaultMaxTokens,
    contextLength: AppConstants.defaultContextLength,
  );

  /// The context length to send to a remote server, or null to keep the
  /// server's own configuration.
  int? get requestedContextLength =>
      contextLengthExplicit && contextLength > 0 ? contextLength : null;

  ChatParameters copyWith({
    double? temperature,
    double? topP,
    int? maxTokens,
    int? contextLength,
    bool? contextLengthExplicit,
    bool? contextLengthAssumed,
    bool? contextSlidingEnabled,
    Object? contextHistoryLimit = _unset,
    String? systemPrompt,
    int? topK,
    double? minP,
    double? repeatPenalty,
    bool? sendTemperature,
    bool? sendTopP,
    bool? sendMaxTokens,
    bool? reasoningEnabled,
    ReasoningEffort? reasoningEffort,
    List<String>? reasoningAllowedOptions,
    String? reasoningDefaultOption,
    bool? thinkingByChatTemplate,
    Object? recurrentLoops = _unset,
  }) {
    return ChatParameters(
      temperature: temperature ?? this.temperature,
      topP: topP ?? this.topP,
      maxTokens: maxTokens ?? this.maxTokens,
      contextLength: contextLength ?? this.contextLength,
      contextLengthExplicit:
          contextLengthExplicit ?? this.contextLengthExplicit,
      contextLengthAssumed: contextLengthAssumed ?? this.contextLengthAssumed,
      contextSlidingEnabled:
          contextSlidingEnabled ?? this.contextSlidingEnabled,
      contextHistoryLimit: identical(contextHistoryLimit, _unset)
          ? this.contextHistoryLimit
          : contextHistoryLimit as int?,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      topK: topK ?? this.topK,
      minP: minP ?? this.minP,
      repeatPenalty: repeatPenalty ?? this.repeatPenalty,
      sendTemperature: sendTemperature ?? this.sendTemperature,
      sendTopP: sendTopP ?? this.sendTopP,
      sendMaxTokens: sendMaxTokens ?? this.sendMaxTokens,
      reasoningEnabled: reasoningEnabled ?? this.reasoningEnabled,
      reasoningEffort: reasoningEffort ?? this.reasoningEffort,
      reasoningAllowedOptions:
          reasoningAllowedOptions ?? this.reasoningAllowedOptions,
      reasoningDefaultOption:
          reasoningDefaultOption ?? this.reasoningDefaultOption,
      thinkingByChatTemplate:
          thinkingByChatTemplate ?? this.thinkingByChatTemplate,
      recurrentLoops: identical(recurrentLoops, _unset)
          ? this.recurrentLoops
          : recurrentLoops as int?,
    );
  }
}
