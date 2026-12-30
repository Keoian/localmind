/// Models that need requests of their own on an OpenAI-compatible server,
/// which says nothing about what a model is beyond its name.
library;

/// The sampling NVIDIA recommends for Dory 2.0.
const dory2Temperature = 1.0;
const dory2TopP = 0.95;

/// How many times Dory 2.0 can run its shared block of layers for a token.
const dory2MinLoops = 1;
const dory2MaxLoops = 4;

final _dory2Name = RegExp(r'dory[\s._-]*2(?!\d)');

/// Whether a model is NVIDIA Nemotron Labs Dory 2.0, going by what a server
/// reports for it: its [id], and its [name] and [architecture] when given.
///
/// File and repository names carry `Dory2.0` (`NVIDIA-Nemotron-Labs-
/// Dory2.0-4B-BF16`, and the many conversions of it). `dory` alone is the
/// alias NVIDIA's llama.cpp instructions start the server with, and `dory2`
/// is the architecture a GGUF file names.
bool isDory2Model(String id, {String? name, String? architecture}) {
  if (architecture?.trim().toLowerCase() == 'dory2') return true;
  for (final text in [id, ?name]) {
    final lower = text.trim().toLowerCase();
    if (lower == 'dory' || _dory2Name.hasMatch(lower)) return true;
  }
  return false;
}

/// [value] as a Dory 2.0 loop count, or null when it is not one.
int? dory2LoopsFrom(Object? value) => switch (value) {
  final num loops
      when loops == loops.roundToDouble() &&
          loops >= dory2MinLoops &&
          loops <= dory2MaxLoops =>
    loops.toInt(),
  _ => null,
};
