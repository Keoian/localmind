import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/features/models/components/dory2_settings.dart';
import 'package:localmind/l10n/app_localizations.dart';

void main() {
  Future<void> pump(
    WidgetTester tester, {
    required int? loops,
    required ValueChanged<int?> onChanged,
  }) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: Dory2Settings(
              initialLoops: loops,
              onLoopsChanged: onChanged,
            ),
          ),
        ),
      ),
    );
  }

  ChoiceChip chip(WidgetTester tester, String key) =>
      tester.widget<ChoiceChip>(find.byKey(ValueKey(key)));

  testWidgets('offers the server default and one to four loops', (
    tester,
  ) async {
    final chosen = <int?>[];
    await pump(tester, loops: null, onChanged: chosen.add);

    expect(find.text('Loops'), findsOneWidget);
    expect(chip(tester, 'dory2_loops_default').selected, isTrue);
    for (var loops = 1; loops <= 4; loops++) {
      expect(chip(tester, 'dory2_loops_$loops').selected, isFalse);
    }
    expect(find.byKey(const ValueKey('dory2_loops_5')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('dory2_loops_3')));
    await tester.pump();
    expect(chosen, [3]);
    expect(chip(tester, 'dory2_loops_3').selected, isTrue);
    expect(chip(tester, 'dory2_loops_default').selected, isFalse);

    await tester.tap(find.byKey(const ValueKey('dory2_loops_default')));
    await tester.pump();
    expect(chosen, [3, null]);
    expect(chip(tester, 'dory2_loops_default').selected, isTrue);
  });

  testWidgets('shows the loop count already set and what the sampling is', (
    tester,
  ) async {
    await pump(tester, loops: 2, onChanged: (_) {});

    expect(chip(tester, 'dory2_loops_2').selected, isTrue);
    expect(chip(tester, 'dory2_loops_default').selected, isFalse);
    // Which server takes the loop count with a request, and which does not.
    expect(find.textContaining('vLLM takes this'), findsOneWidget);
    expect(find.textContaining('llama.cpp sets it'), findsOneWidget);
    expect(
      find.text(
        'Chats with this model use temperature 1.0 and top P 0.95, as '
        'NVIDIA recommends, until you set your own in Chat Settings.',
      ),
      findsOneWidget,
    );
  });
}
