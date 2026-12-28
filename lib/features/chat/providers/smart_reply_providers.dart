import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/core/providers/app_providers.dart';
import 'package:localmind/features/conversations/providers/conversation_providers.dart'
    as conv;
import 'package:localmind/features/voice_mode/providers/voice_mode_provider.dart';
import '../data/smart_reply_service.dart';
import '../utils/context_window_trimmer.dart';
import 'chat_notifier.dart';
import 'chat_params_providers.dart';
import 'chat_service_providers.dart';
import 'model_selection_providers.dart';

final smartRepliesProvider = FutureProvider<List<String>>((ref) async {
  final isStreaming = ref.watch(chatProvider.select((s) => s.isStreaming));
  final settings = ref.watch(settingsProvider);
  final voiceState = ref.watch(voiceModeProvider);
  final target = ref.watch(activeChatTargetProvider);
  final chatParams = ref.watch(chatParamsProvider);
  final chatService = ref.watch(chatServiceProvider);

  // The setting hides every suggestion, including cached and fallback ones.
  if (!settings.smartReplyEnabled || target.isImageGeneration) return [];
  if (isStreaming) return [];
  if (voiceState.isActive || voiceState.phase != VoiceModePhase.idle) return [];

  final messages = ref.watch(chatProvider.select((s) => s.messages));
  if (messages.isEmpty) return [];

  final lastMessage = messages.last;
  if (lastMessage.role != MessageRole.assistant ||
      lastMessage.status != MessageStatus.complete ||
      !shouldIncludeMessageInChatContext(lastMessage)) {
    return [];
  }

  // Only watch the smart replies cache fields of the active conversation to avoid
  // invalidating and restarting this provider when conversation title or stats change.
  final cachedData = ref.watch(
    conv.activeConversationProvider.select((c) {
      if (c == null) return null;
      return (
        id: c.id,
        smartRepliesLastMessageId: c.smartRepliesLastMessageId,
        smartReplies: c.smartReplies,
      );
    }),
  );

  if (cachedData != null &&
      cachedData.smartRepliesLastMessageId == lastMessage.id &&
      cachedData.smartReplies != null &&
      cachedData.smartReplies!.isNotEmpty) {
    return cachedData.smartReplies!;
  }

  // If AI title generation is running for this conversation, wait for it first
  // so LLM inference executes sequentially without colliding on local models.
  final chatNotifier = ref.read(chatProvider.notifier);
  await chatNotifier.waitForTitleGeneration(lastMessage.conversationId);

  if (!ref.mounted) return [];
  if (ref.read(chatProvider.select((s) => s.isStreaming))) return [];

  List<String> suggestions = [];

  final server = target.server;
  final modelId = target.effectiveModelId;

  if (server != null && chatService != null && modelId != null) {
    // Ask with the chat exactly as its next message would send it, so the
    // server continues the prompt it already holds instead of reading the
    // whole chat again.
    final addedTokens = SmartReplyService.instructionTokens(
      matchPersonaTone: settings.smartRepliesUsePersona,
    );
    final prefix = await chatNotifier.nextTurnPrefix(
      params: chatParams,
      addedTokens: addedTokens,
      replyTokens: SmartReplyService.replyTokens,
    );
    if (!ref.mounted) return [];
    if (ref.read(chatProvider.select((s) => s.isStreaming))) return [];

    // Without a prefix the messages go out as they are shown, cut to the
    // context the same way.
    final shown = prefix != null
        ? null
        : fitMessagesToContextWindow(
            messages: messages,
            contextLength: chatParams.contextLength,
            maxOutputTokens: SmartReplyService.replyTokens,
            maxHistoryMessages: chatParams.contextHistoryLimit,
            slidingWindowEnabled: chatParams.contextSlidingEnabled,
            extraPromptTokens: addedTokens,
          );
    final fits =
        prefix?.fits ?? (shown!.fits || chatParams.contextLengthAssumed);

    // A chat that fills the context leaves no room to ask: the request
    // would be refused, or would push the chat out of the server's context.
    if (fits) {
      final service = ref.read(smartReplyServiceProvider);
      suggestions = await service.suggestRepliesWithLLM(
        chatService: chatService,
        server: server,
        modelId: modelId,
        messages: prefix?.messages ?? shown!.messages,
        params: chatParams,
        tools: prefix?.tools,
        matchPersonaTone: settings.smartRepliesUsePersona,
        reasoningMandatory: target.selectedModel?.reasoningMandatory ?? false,
      );
      if (!ref.mounted) return [];
    }
  }

  // Keyword-based replies only cover a failed or empty model response.
  if (suggestions.isEmpty) {
    if (!ref.mounted) return [];
    final service = ref.read(smartReplyServiceProvider);
    suggestions = service.getFallbackReplies(lastMessage.content);
  }

  final convId = cachedData?.id ?? lastMessage.conversationId;
  if (suggestions.isNotEmpty) {
    Future.microtask(() {
      if (ref.mounted) {
        ref
            .read(conv.conversationsProvider.notifier)
            .updateSmartReplies(convId, suggestions, lastMessage.id);
      }
    });
  }

  return suggestions;
});
