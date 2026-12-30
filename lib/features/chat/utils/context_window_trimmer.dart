import 'dart:convert';
import 'dart:math';

import '../../../core/models/enums.dart';
import '../data/models/message.dart';
import '../data/tools/tool_definition.dart';
import 'attachment_helpers.dart';

const _charsPerTokenEstimate = 3;
const _framingTokensPerMessage = 12;
const _framingTokensPerTool = 24;
const _tokensPerImageAttachment = 256;

/// The least a tool result is cut down to, in characters, before the reply
/// headroom is given up instead.
const _minToolResultChars = 400;

/// Ends a tool result that was cut to fit, so the model knows text is missing.
const toolResultTruncationMarker = '[truncated to fit the context]';

const _truncationSuffix = '\n\n$toolResultTruncationMarker';

/// Estimates token usage for a single [Message] conservatively enough for
/// non-English text, code, punctuation, tool calls, and template framing.
int estimateMessageTokens(Message message) =>
    _estimateTokens(message, message.content.length);

/// [estimateMessageTokens] for [message] with a content of [contentLength]
/// characters, to price a cut before making it.
int _estimateTokens(Message message, int contentLength) {
  var chars = contentLength;
  final toolCalls = message.toolCalls;
  if (toolCalls != null) {
    for (final call in toolCalls) {
      chars += call.toolName.length + jsonEncode(call.arguments).length;
    }
  }
  chars += message.toolCallId?.length ?? 0;

  var tokens =
      (chars / _charsPerTokenEstimate).ceil() + _framingTokensPerMessage;
  final attachments = message.attachmentPaths;
  if (attachments != null) {
    for (final path in attachments) {
      if (AttachmentHelpers.isImagePath(path)) {
        tokens += _tokensPerImageAttachment;
      }
    }
  }
  return tokens;
}

/// Estimates the tokens of a message with [text] as its content.
int estimateTextTokens(String text) =>
    (text.length / _charsPerTokenEstimate).ceil() + _framingTokensPerMessage;

/// Estimates the tokens the definitions of [tools] take in a request. They
/// are sent with every request that offers them, so they come off the budget
/// like the system prompt does.
int estimateToolDefinitionTokens(Iterable<ToolDefinition> tools) {
  var tokens = 0;
  for (final tool in tools) {
    final chars =
        tool.name.length +
        tool.description.length +
        jsonEncode(tool.inputSchema).length;
    tokens += (chars / _charsPerTokenEstimate).ceil() + _framingTokensPerTool;
  }
  return tokens;
}

/// A conversation cut to a context length.
class ContextFit {
  const ContextFit({
    required this.messages,
    required this.fits,
    required this.promptTokens,
    required this.minReplyTokens,
    required this.contextLength,
    this.droppedMessages = 0,
    this.truncatedToolResults = 0,
  });

  /// What to send. Always holds the current turn: the latest user message
  /// and everything after it.
  final List<Message> messages;

  /// False when the current turn is over the context even with its tool
  /// results cut down and the reply headroom at its minimum. [messages] is
  /// then the shortest form of the turn, for a caller that sends it anyway.
  final bool fits;

  /// The estimated tokens of what is sent: [messages] and the tool
  /// definitions.
  final int promptTokens;

  /// The least room a reply is given.
  final int minReplyTokens;

  /// The estimated tokens the request needs: what is sent and the least
  /// room for a reply.
  int get estimatedTokens => promptTokens + minReplyTokens;

  /// The context length the conversation was cut to.
  final int contextLength;

  /// How many older messages were left out.
  final int droppedMessages;

  /// How many tool results of the current turn were cut short.
  final int truncatedToolResults;
}

/// Cuts [messages] to fit inside [contextLength].
///
/// The conversation is handled in turns. A turn is a user message and what
/// follows it up to the next user message: the assistant's replies, its tool
/// calls and their results.
///
/// 1. Leading system messages always stay. They and [extraPromptTokens]
///    (the tool definitions, and anything else every request carries) come
///    off the budget first, then headroom for the reply.
/// 2. The current turn always stays: the latest user message and everything
///    after it. An empty assistant message at the very end is the slot the
///    reply is written into; it stays too and is not counted.
/// 3. Older turns are added newest first while they fit, and only whole, so
///    a tool call is never sent without its results or the results without
///    the call. [maxHistoryMessages] limits how many messages that may be,
///    counted as the chat reads: a user message is one and the reply to it
///    is one, whatever tool calls, results and partial replies the reply is
///    stored as. The current turn is kept whatever the limit is.
/// 4. When the current turn alone is over the budget, its tool results are
///    cut short, the longest first, and end with [toolResultTruncationMarker].
///    When that is not enough, the reply headroom is given up down to its
///    minimum. When even that is not enough, [ContextFit.fits] is false.
///
/// The headroom for the reply is a share of the context derived from
/// [maxOutputTokens]. A request that needs an exact amount instead, such as
/// a side request with a fixed output limit, gives it as
/// [replyReserveTokens].
///
/// The token counts are estimates that err high.
ContextFit fitMessagesToContextWindow({
  required List<Message> messages,
  required int contextLength,
  int? maxOutputTokens,
  int? maxHistoryMessages,
  bool slidingWindowEnabled = true,
  int extraPromptTokens = 0,
  int? replyReserveTokens,
}) {
  if (messages.isEmpty || !slidingWindowEnabled || contextLength <= 0) {
    return ContextFit(
      messages: List<Message>.from(messages),
      fits: true,
      promptTokens: max(0, extraPromptTokens) + _tokensOf(messages),
      minReplyTokens: 0,
      contextLength: contextLength,
    );
  }

  final leadingSystem = <Message>[];
  var firstConversationIndex = 0;
  while (firstConversationIndex < messages.length &&
      messages[firstConversationIndex].role == MessageRole.system) {
    leadingSystem.add(messages[firstConversationIndex]);
    firstConversationIndex++;
  }

  var conversation = messages.sublist(firstConversationIndex);
  Message? replySlot;
  if (conversation.isNotEmpty && _isReplySlot(conversation.last)) {
    replySlot = conversation.last;
    conversation = conversation.sublist(0, conversation.length - 1);
  }

  final fixedTokens = _tokensOf(leadingSystem) + max<int>(0, extraPromptTokens);
  final replyReserve = replyReserveTokens != null && replyReserveTokens > 0
      ? replyReserveTokens
      : _computeReplyReserve(contextLength, maxOutputTokens);
  final minReplyReserve = min(replyReserve, min(256, contextLength ~/ 4));

  List<Message> assemble(List<Message> history) => [
    ...leadingSystem,
    ..._withoutOrphanedToolResults(history),
    ?replySlot,
  ];

  if (conversation.isEmpty) {
    return ContextFit(
      messages: assemble(const []),
      fits: true,
      promptTokens: fixedTokens,
      minReplyTokens: minReplyReserve,
      contextLength: contextLength,
    );
  }

  // Without a user message there is nothing to split on: the whole
  // conversation is the current turn.
  final lastUser = conversation.lastIndexWhere(
    (message) => message.role == MessageRole.user,
  );
  final currentStart = max(0, lastUser);
  var current = conversation.sublist(currentStart);
  final older = conversation.sublist(0, currentStart);

  final budget = contextLength - fixedTokens - replyReserve;
  var currentTokens = _tokensOf(current);
  var truncatedToolResults = 0;
  var fits = true;
  final keptOlder = <Message>[];

  if (currentTokens > budget) {
    final shrunk = _shrinkToolResults(current, budget);
    current = shrunk.messages;
    truncatedToolResults = shrunk.truncated;
    currentTokens = _tokensOf(current);
    fits = fixedTokens + currentTokens + minReplyReserve <= contextLength;
  } else {
    var remaining = budget - currentTokens;
    var messageCount = _countForLimit(current);
    for (final turn in _turnsOf(older).reversed) {
      final turnTokens = _tokensOf(turn);
      if (turnTokens > remaining) break;
      final turnCount = _countForLimit(turn);
      if (maxHistoryMessages != null &&
          maxHistoryMessages > 0 &&
          messageCount + turnCount > maxHistoryMessages) {
        break;
      }
      keptOlder.insertAll(0, turn);
      remaining -= turnTokens;
      messageCount += turnCount;
    }
  }

  final history = [...keptOlder, ...current];
  return ContextFit(
    messages: assemble(history),
    fits: fits,
    promptTokens: fixedTokens + _tokensOf(history),
    minReplyTokens: minReplyReserve,
    contextLength: contextLength,
    droppedMessages: older.length - keptOlder.length,
    truncatedToolResults: truncatedToolResults,
  );
}

/// Trims [messages] to fit inside [contextLength]: the messages of
/// [fitMessagesToContextWindow], for a caller that has no use for the rest.
List<Message> trimMessagesToContextWindow({
  required List<Message> messages,
  required int contextLength,
  int? maxOutputTokens,
  int? maxHistoryMessages,
  bool slidingWindowEnabled = true,
  int extraPromptTokens = 0,
}) {
  return fitMessagesToContextWindow(
    messages: messages,
    contextLength: contextLength,
    maxOutputTokens: maxOutputTokens,
    maxHistoryMessages: maxHistoryMessages,
    slidingWindowEnabled: slidingWindowEnabled,
    extraPromptTokens: extraPromptTokens,
  ).messages;
}

int _tokensOf(Iterable<Message> messages) {
  var tokens = 0;
  for (final message in messages) {
    tokens += estimateMessageTokens(message);
  }
  return tokens;
}

/// The empty assistant message a reply is streamed into. The chat services
/// leave it out of the request, so it is no part of the conversation.
bool _isReplySlot(Message message) =>
    message.role == MessageRole.assistant &&
    message.content.isEmpty &&
    (message.toolCalls?.isEmpty ?? true) &&
    (message.attachmentPaths?.isEmpty ?? true);

/// How many messages [messages] are for a limit on the history: each user
/// message is one, and so is each reply, which is everything between two
/// user messages. A reply that used tools is stored as many messages (one
/// per round of calls and one per result) and still reads as one reply, so a
/// limit counted in stored messages would drop a whole turn for its tools.
int _countForLimit(List<Message> messages) {
  var count = 0;
  var inReply = false;
  for (final message in messages) {
    if (message.role == MessageRole.user) {
      count++;
      inReply = false;
    } else if (!inReply) {
      count++;
      inReply = true;
    }
  }
  return count;
}

/// [messages] split into turns, each starting at a user message. Assistant
/// and tool messages ahead of the first user message belong to no turn and
/// are left out, so that what is sent starts with a user message.
List<List<Message>> _turnsOf(List<Message> messages) {
  final turns = <List<Message>>[];
  for (final message in messages) {
    if (message.role == MessageRole.user) {
      turns.add([message]);
    } else if (turns.isNotEmpty) {
      turns.last.add(message);
    }
  }
  return turns;
}

/// Tool results whose call is not in [messages] are dropped: a result
/// without its call makes servers reject the request.
List<Message> _withoutOrphanedToolResults(List<Message> messages) {
  final callIds = {
    for (final message in messages)
      for (final call in message.toolCalls ?? const <ToolCallData>[]) call.id,
  };
  return [
    for (final message in messages)
      if (message.role != MessageRole.tool ||
          callIds.contains(message.toolCallId))
        message,
  ];
}

/// Cuts the tool results in [turn] to one common length, the largest that
/// brings the turn within [budget] tokens, so the longest results give up
/// the most. No result goes below [_minToolResultChars]; when that is still
/// over the budget, the turn is returned at that minimum.
({List<Message> messages, int truncated}) _shrinkToolResults(
  List<Message> turn,
  int budget,
) {
  var longest = 0;
  for (final message in turn) {
    if (message.role == MessageRole.tool) {
      longest = max(longest, message.content.length);
    }
  }
  if (longest <= _minToolResultChars + _truncationSuffix.length) {
    return (messages: turn, truncated: 0);
  }

  int tokensAt(int cap) {
    var tokens = 0;
    for (final message in turn) {
      tokens += message.role == MessageRole.tool
          ? _estimateTokens(message, _cutLength(message.content, cap))
          : estimateMessageTokens(message);
    }
    return tokens;
  }

  var low = _minToolResultChars;
  var high = longest;
  while (low < high) {
    final middle = (low + high + 1) ~/ 2;
    if (tokensAt(middle) <= budget) {
      low = middle;
    } else {
      high = middle - 1;
    }
  }

  var truncated = 0;
  final messages = [
    for (final message in turn)
      if (message.role == MessageRole.tool &&
          _cutLength(message.content, low) < message.content.length)
        () {
          truncated++;
          return message.copyWith(content: _cut(message.content, low));
        }()
      else
        message,
  ];
  return (messages: messages, truncated: truncated);
}

/// How long [content] is once cut to [cap] characters and marked. Content
/// that the marker would not make shorter is left whole.
int _cutLength(String content, int cap) =>
    content.length <= cap + _truncationSuffix.length
    ? content.length
    : cap + _truncationSuffix.length;

String _cut(String content, int cap) {
  if (content.length <= cap + _truncationSuffix.length) return content;
  var end = cap;
  // Not between the two halves of one character.
  if (end > 0 && _isHighSurrogate(content.codeUnitAt(end - 1))) end--;
  return '${content.substring(0, end)}$_truncationSuffix';
}

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

int _computeReplyReserve(int contextLength, int? maxOutputTokens) {
  if (maxOutputTokens != null && maxOutputTokens > 0) {
    final capped = min(maxOutputTokens, (contextLength * 0.35).floor());
    final floor = min(256, contextLength ~/ 4);
    return max(0, max(capped, floor));
  }
  final defaultReserve = min(1024, (contextLength * 0.20).floor());
  final floor = contextLength >= 512 ? 128 : contextLength ~/ 4;
  return max(0, max(defaultReserve, floor));
}
