import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/providers/app_providers.dart';
import 'package:localmind/features/chat/data/models/chat_parameters.dart';
import 'package:localmind/features/chat/providers/chat_providers.dart';
import 'package:localmind/features/chat/views/components/token_usage_indicator.dart';
import 'package:localmind/features/settings/data/models/app_settings.dart';
import 'package:localmind/l10n/app_localizations.dart';

class _TestChatNotifier extends ChatNotifier {
  @override
  ChatState build() => const ChatState();
}

class _FixedSettingsNotifier extends SettingsNotifier {
  _FixedSettingsNotifier(this._settings);
  final AppSettings _settings;

  @override
  AppSettings build() => _settings;
}

Widget _host({
  required int totalTokenCount,
  required int contextLength,
  bool alwaysShow = false,
}) {
  return ProviderScope(
    overrides: [
      chatParamsProvider.overrideWithValue(
        ChatParameters(
          temperature: 0.7,
          topP: 0.9,
          maxTokens: 2048,
          contextLength: contextLength,
        ),
      ),
      chatProvider.overrideWith(_TestChatNotifier.new),
      settingsProvider.overrideWith(
        () => _FixedSettingsNotifier(
          AppSettings(alwaysShowContextUsage: alwaysShow),
        ),
      ),
    ],
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: TokenUsageIndicator(totalTokenCount: totalTokenCount),
      ),
    ),
  );
}

void main() {
  testWidgets('uses the configured per-chat context length', (tester) async {
    await tester.pumpWidget(_host(totalTokenCount: 8192, contextLength: 16384));

    expect(find.text('50%'), findsOneWidget);
    await tester.tap(find.byType(TokenUsageIndicator));
    await tester.pumpAndSettle();

    expect(find.text('16384'), findsOneWidget);
    expect(find.text('50.0%'), findsOneWidget);
  });

  testWidgets('stays hidden under half the context by default', (tester) async {
    await tester.pumpWidget(_host(totalTokenCount: 8000, contextLength: 16384));

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('%'), findsNothing);
  });

  testWidgets('shows under half the context when set to always show', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(totalTokenCount: 4096, contextLength: 16384, alwaysShow: true),
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('25%'), findsOneWidget);
  });

  testWidgets('a little use of a large context does not read as none', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(totalTokenCount: 3000, contextLength: 1000000, alwaysShow: true),
    );

    expect(find.text('<1%'), findsOneWidget);
    await tester.tap(find.byType(TokenUsageIndicator));
    await tester.pumpAndSettle();

    expect(find.text('3000'), findsOneWidget);
    expect(find.text('0.3%'), findsOneWidget);
  });

  testWidgets('shows 0% in a chat with no messages when set to always show', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(totalTokenCount: 0, contextLength: 16384, alwaysShow: true),
    );

    expect(find.text('0%'), findsOneWidget);
  });

  testWidgets('stays hidden without a context length, even when set to always '
      'show', (tester) async {
    await tester.pumpWidget(
      _host(totalTokenCount: 3000, contextLength: 0, alwaysShow: true),
    );

    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  test('always show is off by default and survives a save', () {
    expect(AppSettings().alwaysShowContextUsage, isFalse);
    expect(
      AppSettings.fromMap(const <String, dynamic>{}).alwaysShowContextUsage,
      isFalse,
    );
    expect(
      AppSettings.fromMap(
        AppSettings(alwaysShowContextUsage: true).toMap(),
      ).alwaysShowContextUsage,
      isTrue,
    );
  });
}
