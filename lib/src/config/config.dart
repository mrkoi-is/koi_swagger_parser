import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../preset/preset.dart';
import '../util/utils.dart';

enum ResponseWrapperMode { passthrough, externalGeneric }

class KoiSwaggerConfig {
  KoiSwaggerConfig({
    required this.configPath,
    required this.workingDirectory,
    required this.input,
    required this.output,
    required this.generation,
  });

  final String? configPath;
  final String workingDirectory;
  final InputConfig input;
  final OutputConfig output;
  final GenerationConfig generation;

  static Future<KoiSwaggerConfig> load({
    String? configPath,
    String? workingDirectory,
  }) {
    return KoiSwaggerConfigLoader.load(
      configPath: configPath,
      workingDirectory: workingDirectory,
    );
  }
}

class InputConfig {
  const InputConfig({required this.swaggerUrls});

  final List<String> swaggerUrls;
}

class OutputConfig {
  const OutputConfig({
    required this.baseDir,
    required this.apiDir,
    required this.modelsDir,
    required this.splitByTags,
    required this.extractVersionFromUrl,
    this.includedTags,
    this.excludedTags,
  });

  final String baseDir;
  final String apiDir;
  final String modelsDir;
  final List<String>? includedTags;
  final List<String>? excludedTags;
  final bool splitByTags;
  final bool extractVersionFromUrl;
}

class GenerationConfig {
  const GenerationConfig({
    required this.preset,
    required this.api,
    required this.models,
    required this.formatting,
  });

  final GeneratorPreset preset;
  final ApiGenerationConfig api;
  final ModelGenerationConfig models;
  final FormattingConfig formatting;
}

class ApiGenerationConfig {
  const ApiGenerationConfig({
    required this.enabled,
    required this.useRetrofit,
    required this.cancelTokenSupport,
    required this.client,
    required this.responseWrapper,
  });

  final bool enabled;
  final bool useRetrofit;
  final bool cancelTokenSupport;
  final ClientConfig client;
  final ResponseWrapperConfig responseWrapper;
}

class ClientConfig {
  const ClientConfig({required this.className, required this.fileName});

  final String className;
  final String fileName;
}

class ResponseWrapperConfig {
  const ResponseWrapperConfig({
    required this.mode,
    required this.successDataField,
    required this.detectStandardEnvelope,
    this.externalImport,
    this.externalClassName,
  });

  final ResponseWrapperMode mode;
  final String successDataField;
  final bool detectStandardEnvelope;
  final String? externalImport;
  final String? externalClassName;
}

class ModelGenerationConfig {
  const ModelGenerationConfig({
    required this.enabled,
    required this.classPrefix,
    required this.defaultNonNullableListToEmpty,
    required this.jsonSerializable,
  });

  final bool enabled;
  final String classPrefix;
  final bool defaultNonNullableListToEmpty;
  final JsonSerializableConfig jsonSerializable;
}

class JsonSerializableConfig {
  const JsonSerializableConfig({
    required this.checked,
    required this.explicitToJson,
    required this.includeIfNull,
  });

  final bool checked;
  final bool explicitToJson;
  final bool includeIfNull;
}

class FormattingConfig {
  const FormattingConfig({
    required this.runDartFormat,
    required this.runDartFix,
  });

  final bool runDartFormat;
  final bool runDartFix;
}

class KoiSwaggerConfigLoader {
  static const List<String> _defaultNames = <String>[
    'koi_swagger_parser.yaml',
    'koi_swagger_parser.yml',
    'generator_config.yaml',
    'generator_config.yml',
  ];

  static Future<KoiSwaggerConfig> load({
    String? configPath,
    String? workingDirectory,
  }) async {
    final cwd = p.normalize(workingDirectory ?? Directory.current.path);
    final resolvedConfig = configPath == null
        ? _findConfigFile(cwd)
        : _resolvePath(configPath, cwd);
    final configDir = resolvedConfig == null ? cwd : p.dirname(resolvedConfig);
    final rawConfig = resolvedConfig == null
        ? <String, dynamic>{}
        : await _readConfigFile(resolvedConfig);

    final output = rawConfig['output'] as Map<String, dynamic>?;
    final generation = rawConfig['generation'] as Map<String, dynamic>?;
    final preset = generation?['preset'] as Map<String, dynamic>?;
    final api = generation?['api'] as Map<String, dynamic>?;
    final models = generation?['models'] as Map<String, dynamic>?;
    final formatting = rawConfig['formatting'] as Map<String, dynamic>?;
    final responseWrapper = api?['response_wrapper'] as Map<String, dynamic>?;
    final externalGeneric =
        responseWrapper?['external_generic'] as Map<String, dynamic>?;
    final client = api?['client'] as Map<String, dynamic>?;
    final jsonSerializable =
        models?['json_serializable'] as Map<String, dynamic>?;

    final baseDir = _resolvePath(
      output?['base_dir'] as String? ?? './lib/src',
      configDir,
    );
    final apiDir = _resolvePath(
      output?['api_dir'] as String? ?? p.join(baseDir, 'api'),
      configDir,
    );
    final modelsDir = _resolvePath(
      output?['models_dir'] as String? ?? p.join(baseDir, 'api_models'),
      configDir,
    );

    final legacyBaseResultImport = api?['base_result_import'] as String?;
    final wrapperMode = _parseWrapperMode(
      responseWrapper?['mode'] as String?,
      legacyBaseResultImport: legacyBaseResultImport,
    );

    return KoiSwaggerConfig(
      configPath: resolvedConfig,
      workingDirectory: cwd,
      input: InputConfig(
        swaggerUrls: _parseSwaggerUrls(
          rawConfig['input'] as Map<String, dynamic>?,
          configDir,
        ),
      ),
      output: OutputConfig(
        baseDir: baseDir,
        apiDir: apiDir,
        modelsDir: modelsDir,
        includedTags: _stringList(output?['included_tags']),
        excludedTags: _stringList(output?['excluded_tags']),
        splitByTags: output?['split_by_tags'] as bool? ?? true,
        extractVersionFromUrl:
            output?['extract_version_from_url'] as bool? ?? false,
      ),
      generation: GenerationConfig(
        preset: GeneratorPresetRegistry.resolve(preset?['name'] as String?),
        api: ApiGenerationConfig(
          enabled: api?['enabled'] as bool? ?? true,
          useRetrofit: api?['use_retrofit'] as bool? ?? true,
          cancelTokenSupport: api?['cancel_token_support'] as bool? ?? false,
          client: ClientConfig(
            className: sanitizeIdentifier(
              client?['class_name'] as String? ?? 'ApiClient',
              fallback: 'ApiClient',
            ),
            fileName: toSnakeCase(
              client?['file_name'] as String? ?? 'api_client',
            ),
          ),
          responseWrapper: ResponseWrapperConfig(
            mode: wrapperMode,
            successDataField:
                responseWrapper?['success_data_field'] as String? ?? 'data',
            detectStandardEnvelope:
                responseWrapper?['detect_standard_envelope'] as bool? ?? true,
            externalImport:
                externalGeneric?['import'] as String? ?? legacyBaseResultImport,
            externalClassName:
                externalGeneric?['class_name'] as String? ??
                (legacyBaseResultImport == null ? null : 'BaseResult'),
          ),
        ),
        models: ModelGenerationConfig(
          enabled: models?['enabled'] as bool? ?? true,
          classPrefix: sanitizeIdentifier(
            models?['class_prefix'] as String? ?? 'Koi',
            fallback: 'Koi',
          ),
          defaultNonNullableListToEmpty:
              models?['default_non_nullable_list_to_empty'] as bool? ?? true,
          jsonSerializable: JsonSerializableConfig(
            checked: jsonSerializable?['checked'] as bool? ?? true,
            explicitToJson:
                jsonSerializable?['explicit_to_json'] as bool? ?? true,
            includeIfNull:
                jsonSerializable?['include_if_null'] as bool? ?? false,
          ),
        ),
        formatting: FormattingConfig(
          runDartFormat: formatting?['run_dart_format'] as bool? ?? true,
          runDartFix: formatting?['run_dart_fix'] as bool? ?? false,
        ),
      ),
    );
  }

  static Future<Map<String, dynamic>> _readConfigFile(String path) async {
    final file = File(path);
    final exists = file.existsSync();
    if (exists == false) {
      throw FileSystemException('配置文件不存在。', path);
    }
    final yaml = loadYaml(await file.readAsString());
    return yamlToMap(yaml);
  }

  static String? _findConfigFile(String cwd) {
    for (final name in _defaultNames) {
      final candidate = p.join(cwd, name);
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  static String _resolvePath(String rawPath, String baseDir) {
    final trimmed = rawPath.trim();
    if (trimmed.startsWith('file://')) {
      return p.normalize(Uri.parse(trimmed).toFilePath());
    }
    if (p.isAbsolute(trimmed)) {
      return p.normalize(trimmed);
    }
    return p.normalize(p.join(baseDir, trimmed));
  }

  static List<String> _parseSwaggerUrls(
    Map<String, dynamic>? input,
    String configDir,
  ) {
    final sources = input?['swagger_urls'];
    if (sources is List) {
      final result = <String>[];
      for (final item in sources) {
        if (item is String && item.trim().isNotEmpty) {
          result.add(_normalizeSource(item, configDir));
          continue;
        }
        if (item is Map<String, dynamic>) {
          final enabled = item['enabled'] as bool? ?? true;
          final url = item['url'] as String?;
          final hasUrl = url?.trim().isNotEmpty ?? false;
          if (enabled && hasUrl) {
            result.add(_normalizeSource(url ?? '', configDir));
          }
        }
      }
      return result;
    }
    return <String>[];
  }

  static String _normalizeSource(String raw, String configDir) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('file://') || isHttpUrl(trimmed)) {
      return trimmed;
    }
    return _resolvePath(trimmed, configDir);
  }

  static List<String>? _stringList(dynamic value) {
    if (value is List) {
      final result = value
          .map((item) => item.toString().trim())
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
      return result.isEmpty ? null : result;
    }
    return null;
  }

  static ResponseWrapperMode _parseWrapperMode(
    String? rawMode, {
    String? legacyBaseResultImport,
  }) {
    if (rawMode == null || rawMode.trim().isEmpty) {
      return legacyBaseResultImport == null
          ? ResponseWrapperMode.passthrough
          : ResponseWrapperMode.externalGeneric;
    }
    switch (rawMode.trim()) {
      case 'passthrough':
        return ResponseWrapperMode.passthrough;
      case 'external_generic':
        return ResponseWrapperMode.externalGeneric;
      default:
        throw ArgumentError.value(
          rawMode,
          'response_wrapper.mode',
          '未知的 wrapper 模式。',
        );
    }
  }
}
