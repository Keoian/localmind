import 'dart:math' show min;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/core/providers/app_providers.dart';
import 'package:localmind/features/conversations/providers/conversation_providers.dart'
    as conv;
import 'package:localmind/features/models/data/models/model_family.dart';
import 'package:localmind/features/models/data/models/model_info.dart';
import 'package:localmind/features/personas/data/models/persona.dart';
import 'package:localmind/features/personas/providers/personas_providers.dart';
import 'package:localmind/features/personas/utils/persona_prompt_utils.dart';
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/providers/server_providers.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import '../data/models/chat_parameters.dart';
import '../utils/context_length_resolver.dart';
import 'chat_reasoning_providers.dart';
import 'model_selection_providers.dart';

/// The sampling a chat gets from its model instead of the app's defaults,
/// for a model that comes with settings of its own. Each value is null when
/// the app's setting applies: the model has none, or the user has set
/// their own.
///
/// Dory 2.0 is the one such model: NVIDIA recommends temperature 1.0 and
/// top P 0.95 for it, away from the app's 0.7 and 0.9.
final modelSamplingProvider = Provider<({double? temperature, double? topP})>((
  ref,
) {
  final selected = ref.watch(selectedModelProvider);
  if (selected == null || !selected.isDory2) {
    return (temperature: null, topP: null);
  }
  Server? activeServer;
  try {
    activeServer = ref.watch(activeServerProvider);
  } on ProviderException catch (e) {
    if (!_isUnimplementedProviderError(e)) rethrow;
    return (temperature: null, topP: null);
  } on UnimplementedError {
    return (temperature: null, topP: null);
  }
  if (selected.serverId != activeServer?.id) {
    return (temperature: null, topP: null);
  }
  final (ownTemperature, ownTopP) = ref.watch(
    settingsProvider.select((s) => (s.hasOwnTemperature, s.hasOwnTopP)),
  );
  return (
    temperature: ownTemperature ? null : dory2Temperature,
    topP: ownTopP ? null : dory2TopP,
  );
});

final chatParamsProvider = Provider<ChatParameters>((ref) {
  final settings = ref.watch(settingsProvider);
  final activeConv = ref.watch(conv.activeConversationProvider);
  final selected = ref.watch(selectedModelProvider);
  Server? activeServer;
  var hasActiveServerProvider = true;
  try {
    activeServer = ref.watch(activeServerProvider);
  } on ProviderException catch (e) {
    if (!_isUnimplementedProviderError(e)) rethrow;
    // Minimal ProviderContainer tests that omit sharedPreferencesProvider
    // surface UnimplementedError wrapped in nested ProviderExceptions.
    hasActiveServerProvider = false;
  } on UnimplementedError {
    hasActiveServerProvider = false;
  }
  // Ignore a stale selectedModel left behind when switching servers (mirroring
  // activeChatTargetProvider).
  final ModelInfo? selectedModel = !hasActiveServerProvider
      ? selected
      : (selected != null && selected.serverId == activeServer?.id
            ? selected
            : null);

  final isDory2 = selectedModel != null && selectedModel.isDory2;
  final reasoningConfig = ref.watch(chatReasoningConfigProvider);
  final modelSupportsReasoning = selectedModel?.supportsReasoning ?? false;
  // Mandatory-reasoning models can't run with thinking off, so force it on
  // regardless of the toggle state.
  final reasoningEnabled = modelSupportsReasoning
      ? (selectedModel!.reasoningMandatory ? true : reasoningConfig.enabled)
      : null;

  final contextLengthExplicit =
      activeConv?.contextLength != null || settings.contextLengthOverridden;
  // Server-default mode: size history truncation to the context the model
  // is actually loaded with (when the server reports it) rather than 4096.
  final loadedContext = contextLengthExplicit
      ? null
      : ref.watch(activeModelContextLengthProvider).value;
  final onDevice =
      (activeServer?.isOnDevice ?? false) ||
      selectedModel?.serverType == ServerType.onDevice;
  final resolvedContext = resolveContextLength(
    configured: settings.contextLength,
    configuredByUser: settings.contextLengthOverridden,
    chatOverride: activeConv?.contextLength,
    reported: loadedContext,
    onDevice: onDevice,
    onDeviceLimit: selectedModel?.serverType == ServerType.onDevice
        ? selectedModel?.contextLength
        : null,
  );
  final contextLength = resolvedContext.tokens;

  String? systemPrompt;
  if (activeConv?.systemPrompt != null &&
      activeConv!.systemPrompt!.trim().isNotEmpty) {
    systemPrompt = activeConv.systemPrompt;
  }
  Persona? persona;
  if (activeConv?.personaId != null) {
    final personasAsync = ref.watch(personasNotifierProvider);
    final personas = personasAsync.value ?? [];
    final selectedPersonas = PersonaPromptUtils.resolvePersonas(
      activeConv!.personaId,
      personas,
    );
    if (selectedPersonas.isNotEmpty) {
      persona = selectedPersonas.first;
      systemPrompt ??= PersonaPromptUtils.combineSystemPrompts(
        selectedPersonas,
      );
    }
  }

  // Precedence for sampling: per-chat > persona > the user's own default >
  // the model's own sampling > app default.
  final modelSampling = ref.watch(modelSamplingProvider);
  double temperature = modelSampling.temperature ?? settings.temperature;
  double topP = modelSampling.topP ?? settings.topP;
  // Precedence for maxTokens: per-chat > persona > per-model > global default.
  int maxTokens = settings.maxTokens;

  final modelMaxTokens = selectedModel == null
      ? null
      : settings.maxTokensForModel(selectedModel.serverId, selectedModel.id);
  if (modelMaxTokens != null) maxTokens = modelMaxTokens;

  final personaParams = persona?.preferredParams;
  if (personaParams != null) {
    final personaTemp = personaParams['temperature'];
    if (personaTemp is num && personaTemp.isFinite) {
      temperature = personaTemp.toDouble();
    }
    final personaTopP = personaParams['topP'];
    if (personaTopP is num && personaTopP.isFinite) {
      topP = personaTopP.toDouble();
    }
    final personaMaxTokens = AppSettings.maxTokensFrom(
      personaParams['maxTokens'],
    );
    if (personaMaxTokens != null) {
      maxTokens = personaMaxTokens;
    }
  }

  if (activeConv?.temperature != null) {
    temperature = activeConv!.temperature!;
  }
  if (activeConv?.topP != null) {
    topP = activeConv!.topP!;
  }
  final chatMaxTokens = AppSettings.maxTokensFrom(activeConv?.maxTokens);
  if (chatMaxTokens != null) {
    maxTokens = chatMaxTokens;
  }

  // Clamp maxTokens to the known context window so requests never ask for
  // more output tokens than the model/configuration supports.
  final modelContext =
      selectedModel?.contextLength != null && selectedModel!.contextLength! > 0
      ? selectedModel.contextLength!
      : null;
  final knownContext = contextLengthExplicit
      ? (modelContext != null
            ? min(contextLength, modelContext)
            : contextLength)
      : (loadedContext != null && loadedContext > 0
            ? contextLength
            : modelContext);
  if (knownContext != null && knownContext > 0) {
    maxTokens = min(maxTokens, knownContext);
  }

  // Fallback-only: never stacks with a chat prompt or persona (#81).
  final defaultSystemPrompt = settings.defaultSystemPrompt.trim();
  if (systemPrompt == null && defaultSystemPrompt.isNotEmpty) {
    systemPrompt = defaultSystemPrompt;
  }

  return ChatParameters(
    temperature: temperature,
    topP: topP,
    sendTemperature: settings.sendTemperature,
    sendTopP: settings.sendTopP,
    sendMaxTokens: settings.sendMaxTokens,
    maxTokens: maxTokens,
    contextLength: contextLength,
    contextLengthExplicit: contextLengthExplicit,
    contextLengthAssumed: resolvedContext.isAssumed,
    contextSlidingEnabled: settings.contextSlidingEnabled,
    contextHistoryLimit: settings.contextHistoryLimit,
    systemPrompt: systemPrompt,
    reasoningEnabled: reasoningEnabled,
    reasoningEffort: resolveEffortForModel(
      selectedModel,
      reasoningConfig.effort,
    ),
    reasoningAllowedOptions: selectedModel?.supportedReasoningEfforts,
    reasoningDefaultOption: selectedModel?.defaultReasoningEffort,
    // A server that lists reasoning efforts of its own for the model is
    // answered in those, with `reasoning_effort`.
    thinkingByChatTemplate:
        isDory2 &&
        !hasGranularReasoningChoice(selectedModel.supportedReasoningEfforts),
    recurrentLoops: isDory2
        ? settings.recurrentLoopsForModel(
            selectedModel.serverId,
            selectedModel.id,
          )
        : null,
  );
});

bool _isUnimplementedProviderError(Object error) {
  Object? current = error;
  while (current is ProviderException) {
    current = current.exception;
  }
  return current is UnimplementedError;
}
