/// The Dart representation generated for multipart binary fields.
enum BinaryTransportStyle {
  /// Uses Dio's `MultipartFile`.
  multipartFile,

  /// Uses `dart:io`'s `File`.
  file,

  /// Uses a byte list.
  bytes,

  /// Uses a string value.
  string,
}

/// A named set of compatibility defaults for generated Dart code.
class GeneratorPreset {
  /// Creates a generator preset.
  const GeneratorPreset({
    required this.name,
    required this.multipartBinaryStyle,
    required this.description,
  });

  /// The stable configuration name of this preset.
  final String name;

  /// The Dart representation used for multipart binary fields.
  final BinaryTransportStyle multipartBinaryStyle;

  /// A human-readable English description of this preset.
  final String description;
}

/// Resolves the built-in generator presets by name.
class GeneratorPresetRegistry {
  GeneratorPresetRegistry._();

  /// The Retrofit, Dio, and Freezed preset used by Koi Flutter projects.
  static const GeneratorPreset koiFlutter = GeneratorPreset(
    name: 'koi_flutter',
    multipartBinaryStyle: BinaryTransportStyle.multipartFile,
    description:
        'Koi Flutter preset for Retrofit, Dio, and Freezed projects. '
        'Multipart binary fields use MultipartFile by default.',
  );

  /// Resolves [rawName] to a built-in preset.
  ///
  /// An omitted or empty name resolves to [koiFlutter]. Throws
  /// [ArgumentError] when the requested preset is unknown.
  static GeneratorPreset resolve(String? rawName) {
    final name = rawName?.trim();
    if (name == null || name.isEmpty || name == koiFlutter.name) {
      return koiFlutter;
    }

    throw ArgumentError.value(
      name,
      'generation.preset.name',
      'Unknown preset.',
    );
  }
}
