enum BinaryTransportStyle { multipartFile, file, bytes, string }

class GeneratorPreset {
  const GeneratorPreset({
    required this.name,
    required this.multipartBinaryStyle,
    required this.description,
  });

  final String name;
  final BinaryTransportStyle multipartBinaryStyle;
  final String description;
}

class GeneratorPresetRegistry {
  static const GeneratorPreset koiFlutter = GeneratorPreset(
    name: 'koi_flutter',
    multipartBinaryStyle: BinaryTransportStyle.multipartFile,
    description:
        'Koi Flutter preset，面向 Retrofit + Dio + Freezed 场景，'
        'multipart 二进制字段默认生成为 MultipartFile。',
  );

  static GeneratorPreset resolve(String? rawName) {
    final name = rawName?.trim();
    if (name == null || name.isEmpty || name == koiFlutter.name) {
      return koiFlutter;
    }

    throw ArgumentError.value(name, 'generation.preset.name', '未知的 preset。');
  }
}
