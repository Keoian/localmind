import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/logger/app_logger.dart';
import '../../../core/models/enums.dart';
import '../../servers/data/models/server.dart';
import 'chat_service.dart';
import 'models/chat_parameters.dart';
import 'models/message.dart';
import 'tools/tool_definition.dart';

class SmartReplyService {
  /// How many suggestions are shown under a reply.
  static const int maxSuggestions = 3;

  /// Longest suggestion that still reads as a chip. Longer ones are dropped
  /// rather than cut short.
  static const int maxSuggestionLength = 80;

  /// Room for the model to think briefly and still finish three short
  /// replies. Models that can't switch thinking off spent the old limit of
  /// 128 tokens before writing anything.
  static const int _maxTokens = 512;

  static final RegExp _greetingPattern = RegExp(
    r'\b(?:hello|hi|hey|greetings|good morning|good afternoon|good evening|welcome)\b',
    caseSensitive: false,
  );

  final Map<String, Future<List<String>>> _inFlightSuggestions = {};

  /// Asks the model for replies the user might send next.
  ///
  /// [messages], [tools] and [params] are what the next chat message would
  /// be sent with (see `ChatNotifier.nextTurnPrefix`). The request is that
  /// chat with one instruction added at the end, so a server that has
  /// already processed the chat only reads the instruction. Changing
  /// anything earlier in the request (the system prompt, the history, the
  /// tool list) makes the server read the whole chat again.
  ///
  /// [matchPersonaTone] lets the replies follow the tone of the chat's
  /// persona; otherwise they are asked for in a plain voice.
  /// [reasoningMandatory] is true for a model that can't answer without
  /// thinking.
  Future<List<String>> suggestRepliesWithLLM({
    required ChatService chatService,
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
    List<ToolDefinition>? tools,
    bool matchPersonaTone = false,
    bool reasoningMandatory = false,
  }) async {
    if (messages.isEmpty) return [];

    final lastMessage = messages.last;
    final requestKey =
        '${lastMessage.conversationId}:${lastMessage.id}:$modelId';
    final existing = _inFlightSuggestions[requestKey];
    if (existing != null) return existing;

    final request = _suggestRepliesWithLLM(
      chatService: chatService,
      server: server,
      modelId: modelId,
      messages: messages,
      params: params,
      tools: tools,
      matchPersonaTone: matchPersonaTone,
      reasoningMandatory: reasoningMandatory,
    );
    _inFlightSuggestions[requestKey] = request;
    try {
      return await request;
    } finally {
      if (identical(_inFlightSuggestions[requestKey], request)) {
        _inFlightSuggestions.remove(requestKey);
      }
    }
  }

  /// The instruction added after the chat. It has to carry the whole task:
  /// the system prompt in front of it is the chat's own.
  @visibleForTesting
  static String instructionFor({
    required bool matchPersonaTone,
    required bool hasTools,
  }) {
    final tone = matchPersonaTone
        ? 'Match the tone of this conversation. '
        : 'Write them in a plain, neutral voice, whatever persona the assistant has. ';
    final noTools = hasTools ? 'Do not call any tools. ' : '';
    return 'Do not answer or continue the conversation above. Instead, suggest 3 short, natural, context-appropriate reply options that the user (human) might want to send next. '
        '$tone$noTools'
        'Return them strictly as a JSON array of strings, for example: ["Reply 1", "Reply 2", "Reply 3"]. '
        'Each reply should be brief (under 8 words). Return ONLY the raw JSON array, with no markdown code block formatting (do not wrap in ```json), explanations, or extra text.';
  }

  /// [params] for a suggestion request: the chat's own settings with a low
  /// temperature, a small output limit, and thinking off where the model
  /// allows it.
  ///
  /// Thinking is left as the chat has it when the model can't run without
  /// it, or doesn't offer "off". Sending a different effort there would
  /// fail on some servers and change the start of the prompt on others.
  @visibleForTesting
  static ChatParameters suggestionParams(
    ChatParameters params, {
    bool reasoningMandatory = false,
  }) {
    final adjusted = params.copyWith(temperature: 0.2, maxTokens: _maxTokens);
    if (params.reasoningEnabled != true || reasoningMandatory) return adjusted;
    final allowed = params.reasoningAllowedOptions
        ?.map((option) => option.trim().toLowerCase())
        .where((option) => option.isNotEmpty)
        .toSet();
    final offAllowed =
        allowed == null || allowed.isEmpty || allowed.contains('off');
    return offAllowed ? adjusted.copyWith(reasoningEnabled: false) : adjusted;
  }

  Future<List<String>> _suggestRepliesWithLLM({
    required ChatService chatService,
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
    List<ToolDefinition>? tools,
    bool matchPersonaTone = false,
    bool reasoningMandatory = false,
  }) async {
    if (messages.isEmpty) return [];

    final lastMessage = messages.last;
    final offeredTools = (tools == null || tools.isEmpty) ? null : tools;

    final promptMessage = Message(
      id: 'smart-reply-prompt',
      conversationId: lastMessage.conversationId,
      role: MessageRole.user,
      content: instructionFor(
        matchPersonaTone: matchPersonaTone,
        hasTools: offeredTools != null,
      ),
      createdAt: DateTime.now(),
    );

    // The chat exactly as sent, then the instruction. Nothing is put in
    // front of the chat, so the server can reuse what it has processed.
    final apiMessages = [...messages, promptMessage];

    try {
      final completer = Completer<String>();
      String accumulatedContent = '';
      var finished = true;

      final stream = chatService.sendMessage(
        server: server,
        modelId: modelId,
        messages: apiMessages,
        params: suggestionParams(
          params,
          reasoningMandatory: reasoningMandatory,
        ),
        // Offered only so the request starts like the chat's. A tool the
        // model calls anyway is never run; the request just yields nothing.
        tools: offeredTools,
      );

      StreamSubscription? subscription;
      subscription = stream.listen(
        (response) {
          if (response.type == ChatResponseType.message &&
              response.content != null) {
            accumulatedContent += response.content!;
          } else if (response.type == ChatResponseType.done) {
            subscription?.cancel();
            if (!completer.isCompleted) {
              completer.complete(accumulatedContent);
            }
          } else if (response.type == ChatResponseType.error) {
            subscription?.cancel();
            if (!completer.isCompleted) {
              completer.completeError(
                response.content ?? 'Unknown streaming error',
              );
            }
          }
        },
        onError: (err) {
          subscription?.cancel();
          if (!completer.isCompleted) {
            completer.completeError(err);
          }
        },
        onDone: () {
          subscription?.cancel();
          if (!completer.isCompleted) {
            completer.complete(accumulatedContent);
          }
        },
        cancelOnError: true,
      );

      final rawResponse = await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          subscription?.cancel();
          finished = false;
          return accumulatedContent;
        },
      );

      return parseSuggestions(rawResponse, finished: finished);
    } catch (e) {
      Log.warning('LLM SmartReply generation failed: $e');
      return [];
    }
  }

  Future<String?> generateUserMessage({
    required ChatService chatService,
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
  }) async {
    if (messages.isEmpty) return null;

    return _generateUserMessageViaChat(
      chatService: chatService,
      server: server,
      modelId: modelId,
      messages: messages,
      params: params,
    );
  }

  Future<String?> _generateUserMessageViaChat({
    required ChatService chatService,
    required Server server,
    required String modelId,
    required List<Message> messages,
    required ChatParameters params,
  }) async {
    final promptMessage = Message(
      id: 'ai-user-response-prompt',
      conversationId: messages.last.conversationId,
      role: MessageRole.user,
      content:
          'Based on the conversation above, write the next user message that a human would naturally send. '
          'Return ONLY the raw message text with no quotes, labels, markdown, or explanation.',
      createdAt: DateTime.now(),
    );

    final suggestionParams = params.copyWith(
      temperature: 0.7,
      maxTokens: 256,
      systemPrompt:
          'You write realistic user messages for chat conversations. Output only the user message text.',
    );

    try {
      final completer = Completer<String>();
      var accumulatedContent = '';

      final stream = chatService.sendMessage(
        server: server,
        modelId: modelId,
        messages: [...messages, promptMessage],
        params: suggestionParams,
      );

      StreamSubscription? subscription;
      subscription = stream.listen(
        (response) {
          if (response.type == ChatResponseType.message &&
              response.content != null) {
            accumulatedContent += response.content!;
          } else if (response.type == ChatResponseType.done) {
            subscription?.cancel();
            if (!completer.isCompleted) {
              completer.complete(accumulatedContent);
            }
          } else if (response.type == ChatResponseType.error) {
            subscription?.cancel();
            if (!completer.isCompleted) {
              completer.completeError(response.content ?? 'Unknown error');
            }
          }
        },
        onError: (err) {
          subscription?.cancel();
          if (!completer.isCompleted) completer.completeError(err);
        },
        onDone: () {
          subscription?.cancel();
          if (!completer.isCompleted) completer.complete(accumulatedContent);
        },
        cancelOnError: true,
      );

      final rawResponse = await completer.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          subscription?.cancel();
          return accumulatedContent;
        },
      );

      return _cleanGeneratedUserMessage(rawResponse);
    } catch (e) {
      Log.warning('AI user message generation failed: $e');
      return null;
    }
  }

  String? _cleanGeneratedUserMessage(String? rawResponse) {
    if (rawResponse == null) return null;
    final cleaned = rawResponse.trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.startsWith('"') && cleaned.endsWith('"')) {
      return cleaned.substring(1, cleaned.length - 1).trim();
    }
    return cleaned;
  }

  static final RegExp _jsonString = RegExp(r'"(?:[^"\\]|\\.)*"');

  /// Turns the model's answer into at most [maxSuggestions] suggestions.
  ///
  /// [finished] is false when the answer was stopped part-way. Whatever was
  /// being written at that point is dropped, so half a reply never becomes
  /// a suggestion.
  @visibleForTesting
  static List<String> parseSuggestions(String text, {bool finished = true}) {
    final cleaned = text.trim();
    if (cleaned.isEmpty) return [];

    // 1. A JSON array, as asked for.
    final startIdx = cleaned.indexOf('[');
    if (startIdx != -1) {
      final endIdx = cleaned.lastIndexOf(']');
      if (endIdx > startIdx) {
        try {
          final decoded = jsonDecode(cleaned.substring(startIdx, endIdx + 1));
          if (decoded is List) return _accept(decoded.whereType<String>());
        } catch (_) {
          // Not valid JSON; see what can be salvaged below.
        }
      }

      // 2. An array that was cut off or is malformed: keep the strings that
      // were completed and leave the unfinished one out.
      final completed = <String>[];
      for (final match in _jsonString.allMatches(cleaned, startIdx)) {
        try {
          final value = jsonDecode(match.group(0)!);
          if (value is String) completed.add(value);
        } catch (_) {
          // Skip a string with a broken escape.
        }
      }
      final salvaged = _accept(completed);
      if (salvaged.isNotEmpty) return salvaged;
    }

    // 3. One suggestion per line (numbered list, bullet points, etc.).
    final lines = [
      for (final line in cleaned.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    if (!finished && lines.isNotEmpty) lines.removeLast();

    final suggestions = <String>[];
    for (var line in lines) {
      // Remove numbered list prefixes like "1. ", "2)", etc.
      // Also remove bullet points like "- ", "* "
      line = line.replaceFirst(RegExp(r'^(\d+\.\s*|\d+\)\s*|[-*+]\s*)'), '');
      line = line.trim();

      // Pieces of JSON or of a code block, and lead-ins such as
      // "Here are three replies:", are not suggestions.
      if (line.startsWith('[') ||
          line.startsWith('{') ||
          line.startsWith('```') ||
          line.endsWith(':')) {
        continue;
      }

      // Strip surrounding quotes if present
      if (line.length >= 2 &&
          ((line.startsWith('"') && line.endsWith('"')) ||
              (line.startsWith("'") && line.endsWith("'")))) {
        line = line.substring(1, line.length - 1).trim();
      }

      suggestions.add(line);
    }
    return _accept(suggestions);
  }

  /// The first [maxSuggestions] usable entries: not empty, not repeated and
  /// short enough to be a chip.
  static List<String> _accept(Iterable<String> candidates) {
    final accepted = <String>[];
    for (final candidate in candidates) {
      final suggestion = candidate.trim();
      if (suggestion.isEmpty || suggestion.length > maxSuggestionLength) {
        continue;
      }
      if (accepted.contains(suggestion)) continue;
      accepted.add(suggestion);
      if (accepted.length == maxSuggestions) break;
    }
    return accepted;
  }

  /// Matches any of [terms] as whole words, so "plan" is not found in
  /// "explanation" or "story" in "history". Plain endings are allowed
  /// ("errors", "crashed").
  static RegExp _anyWord(List<String> terms) => RegExp(
    '\\b(?:${terms.map(RegExp.escape).join('|')})(?:s|es|ed|ing)?\\b',
    caseSensitive: false,
  );

  static final RegExp _gratitudeWords = _anyWord([
    'thank you',
    'thanks',
    'great help',
    'solved',
    'goodbye',
    'bye',
    'see you',
  ]);

  /// Code is recognised by its shape, not by words such as "function" or
  /// "class" that are just as common in ordinary writing.
  static final List<Pattern> _codeShapes = [
    '```',
    'std::',
    'package:',
    RegExp(r'\bpublic\s+static\b'),
    RegExp(r'\bfunction\s*\w*\s*\('),
    RegExp(r'\bclass\s+\w+\s*(?:\{|:|\(|<|extends\b|implements\b)'),
    RegExp(r'^\s*(?:import|from)\s+\S+', multiLine: true),
    RegExp(r'\b(?:const|let|var|final)\s+\w+\s*='),
    RegExp(r'\bdef\s+\w+\s*\('),
    RegExp(r'\bfn\s+\w+\s*[(<]'),
  ];

  /// "problem", "issue", "failed" and "broken" are left out: people use
  /// them about anything, and they turned personal chats into bug reports.
  static final RegExp _debuggingWords = _anyWord([
    'error',
    'exception',
    'crash',
    'bug',
    'debug',
    'stacktrace',
    'stack trace',
    'traceback',
  ]);

  static final RegExp _stepWords = _anyWord([
    'step 1',
    'firstly',
    'secondly',
    'finally',
  ]);

  static final RegExp _yesNoWords = _anyWord([
    'do you',
    'can you',
    'is it',
    'are you',
    'would you',
    'should we',
  ]);

  static final RegExp _writingWords = _anyWord([
    'write',
    'writing',
    'essay',
    'poem',
    'story',
    'summarize',
    'draft',
    'paragraph',
    'grammar',
    'article',
    'translation',
    'translate',
  ]);

  static final RegExp _dataWords = _anyWord([
    'data',
    'json',
    'csv',
    'table',
    'chart',
    'database',
    'sql',
    'format',
    'query',
    'analytics',
  ]);

  static final RegExp _planningWords = _anyWord([
    'plan',
    'planning',
    'idea',
    'brainstorm',
    'suggest',
    'suggestion',
    'recommend',
    'recommendation',
    'options',
    'alternatives',
    'strategies',
    'tips',
  ]);

  /// Stock replies picked from the wording of the assistant's message, for
  /// when the model gave no usable suggestions.
  List<String> getFallbackReplies(String content) {
    final cleanContent = content.trim();
    final lowerContent = cleanContent.toLowerCase();

    // 1. Greetings & Welcomes
    if (_greetingPattern.hasMatch(cleanContent)) {
      return [
        'Hello! How are you?',
        'I have a question',
        'Let\'s get started!',
      ];
    }

    // 2. Gratitude & Farewells
    if (_gratitudeWords.hasMatch(cleanContent)) {
      return ['You\'re welcome!', 'Thanks for your help!', 'Have a great day!'];
    }

    // 3. Code & Programming
    if (_codeShapes.any(cleanContent.contains)) {
      return [
        'Explain this code',
        'How can I improve this?',
        'Add error handling',
        'Write tests for this',
      ];
    }

    // 4. Debugging & Errors
    if (_debuggingWords.hasMatch(cleanContent)) {
      return [
        'How do I fix this error?',
        'What causes this issue?',
        'Show me a fix',
        'How to prevent this?',
      ];
    }

    // 5. Lists & Steps
    final hasNumberedList = RegExp(r'\b\d+\.\s').hasMatch(cleanContent);
    final hasBulletList = RegExp(
      r'^[\s]*[-*+]\s',
      multiLine: true,
    ).hasMatch(cleanContent);
    if (hasNumberedList ||
        hasBulletList ||
        _stepWords.hasMatch(cleanContent) ||
        lowerContent.contains('steps:')) {
      return [
        'Can you elaborate on step 1?',
        'What is the next step?',
        'Give me a summary',
        'Can you simplify this?',
      ];
    }

    // 6. Questions asked by the assistant
    if (cleanContent.endsWith('?')) {
      if (_yesNoWords.hasMatch(cleanContent)) {
        return ['Yes, please.', 'No, thank you.', 'Can you explain more?'];
      }
      return [
        'Sure, tell me more.',
        'I\'m not sure, what do you think?',
        'Can you give me an example?',
      ];
    }

    // 7. Writing & Content Creation
    if (_writingWords.hasMatch(cleanContent)) {
      return [
        'Can you make it shorter?',
        'Make it more professional',
        'Can you change the tone?',
        'Check for grammatical errors',
      ];
    }

    // 8. Data & Tables
    if (_dataWords.hasMatch(cleanContent)) {
      return [
        'Format this as a markdown table',
        'Convert this to JSON',
        'How do I query this?',
        'Summarize key insights',
      ];
    }

    // 9. Planning & Ideas
    if (_planningWords.hasMatch(cleanContent)) {
      return [
        'Give me more options',
        'Which one do you recommend?',
        'What are the pros and cons?',
        'Help me choose between them',
      ];
    }

    // 10. Default General suggestions
    return [
      'Tell me more',
      'Give me an example',
      'Can you explain this simpler?',
      'What are the alternatives?',
    ];
  }

  void reset() {
    _inFlightSuggestions.clear();
  }

  void dispose() {
    _inFlightSuggestions.clear();
  }
}
