import 'package:flutter/material.dart';

import '../../../l10n/app_localizations.dart';
import '../data/models/model_family.dart';

/// What a Dory 2.0 model has to set beyond other models, in the model's
/// options: its loop count, and a note on the sampling its chats get.
class Dory2Settings extends StatefulWidget {
  const Dory2Settings({
    super.key,
    required this.initialLoops,
    required this.onLoopsChanged,
  });

  /// The loop count set for the model, or null when the server decides.
  final int? initialLoops;

  /// Called with the chosen loop count, or null for the server's own.
  final ValueChanged<int?> onLoopsChanged;

  @override
  State<Dory2Settings> createState() => _Dory2SettingsState();
}

class _Dory2SettingsState extends State<Dory2Settings> {
  late int? _loops = widget.initialLoops;

  void _choose(int? loops) {
    setState(() => _loops = loops);
    widget.onLoopsChanged(loops);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final helpStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.dory2_loops_label, style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              key: const ValueKey('dory2_loops_default'),
              label: Text(l10n.dory2_loops_server_default),
              selected: _loops == null,
              onSelected: (_) => _choose(null),
            ),
            for (var loops = dory2MinLoops; loops <= dory2MaxLoops; loops++)
              ChoiceChip(
                key: ValueKey('dory2_loops_$loops'),
                label: Text('$loops'),
                selected: _loops == loops,
                onSelected: (_) => _choose(loops),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(l10n.dory2_loops_help, style: helpStyle),
        const SizedBox(height: 8),
        Text(
          l10n.dory2_sampling_note(
            dory2Temperature.toStringAsFixed(1),
            dory2TopP.toStringAsFixed(2),
          ),
          key: const ValueKey('dory2_sampling_note'),
          style: helpStyle,
        ),
      ],
    );
  }
}
