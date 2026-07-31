import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../diagnostic/diagnostic.dart';
import '../preset/preset.dart';
import '../util/utils.dart';

/// Determines how generated API methods expose successful response payloads.
enum ResponseWrapperMode {
  /// Returns the payload type declared by the OpenAPI operation.
  passthrough,

  /// Wraps the payload in a configured external generic response type.
  externalGeneric,
}

/// Determines whether generated methods expose HTTP response metadata.
enum ResponseMetadataMode {
  /// Returns only the decoded response body.
  body,

  /// Returns Retrofit's `HttpResponse<T>` with status and header metadata.
  httpResponse,
}

/// Determines the Dart type used for binary response bodies.
enum BinaryResponseMode {
  /// Decodes binary response bodies as byte lists.
  bytes,

  /// Exposes binary response bodies as byte streams.
  stream,
}

/// Selects how `build_runner` is invoked after generation.
enum BuildRunnerMode {
  /// Runs one build and exits.
  build,

  /// Watches the project and rebuilds after source changes.
  watch,
}

/// The resolved configuration used for one generation run.
class KoiSwaggerConfig {
  /// Creates a fully resolved generator configuration.
  KoiSwaggerConfig({
    required this.configPath,
    required this.workingDirectory,
    required this.input,
    required this.output,
    required this.generation,
    this.diagnostics = const <KoiDiagnostic>[],
  });

  /// The resolved configuration file path, or `null` when defaults are used.
  final String? configPath;

  /// The project directory against which relative paths are resolved.
  final String workingDirectory;

  /// The configured OpenAPI inputs.
  final InputConfig input;

  /// The configured output locations and filters.
  final OutputConfig output;

  /// The configured code-generation behavior.
  final GenerationConfig generation;

  /// Non-fatal diagnostics produced while loading this configuration.
  final List<KoiDiagnostic> diagnostics;

  /// Loads, validates, and resolves a configuration file.
  ///
  /// When [configPath] is omitted, the loader searches [workingDirectory], or
  /// the current directory, for a supported default configuration filename.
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

/// Overrides the generated Dart name and description of one enum value.
class EnumValueMapping {
  /// Creates an enum value override.
  const EnumValueMapping({required this.name, this.description});

  /// The Dart enum member name to generate.
  final String name;

  /// An optional description used in generated Dart documentation.
  final String? description;
}

/// Declares the OpenAPI documents to load.
class InputConfig {
  /// Creates an input configuration from local paths or HTTP(S) URLs.
  const InputConfig({required this.swaggerUrls});

  /// Ordered OpenAPI document sources to merge and parse.
  final List<String> swaggerUrls;
}

/// Controls generated output locations, filtering, and file lifecycle.
class OutputConfig {
  /// Creates an output configuration.
  const OutputConfig({
    required this.baseDir,
    required this.apiDir,
    required this.modelsDir,
    required this.splitByTags,
    required this.extractVersionFromUrl,
    this.cleanStaleFiles = true,
    this.skipIfUnchanged = true,
    this.manifestPath = '.dart_tool/koi_swagger_parser/manifest.json',
    this.includedTags,
    this.excludedTags,
    this.includedPaths,
    this.excludedPaths,
    this.includedOperations,
    this.excludedOperations,
    this.includedModels,
    this.excludedModels,
  });

  /// Root directory for generated Dart source.
  final String baseDir;

  /// Directory for generated API client files.
  final String apiDir;

  /// Directory for generated model files.
  final String modelsDir;

  /// Tag patterns included in generation, or `null` to include every tag.
  final List<String>? includedTags;

  /// Tag patterns excluded from generation.
  final List<String>? excludedTags;

  /// OpenAPI path patterns included in generation.
  final List<String>? includedPaths;

  /// OpenAPI path patterns excluded from generation.
  final List<String>? excludedPaths;

  /// Operation IDs included in generation.
  final List<String>? includedOperations;

  /// Operation IDs excluded from generation.
  final List<String>? excludedOperations;

  /// Schema names included in generation.
  final List<String>? includedModels;

  /// Schema names excluded from generation.
  final List<String>? excludedModels;

  /// Whether API clients are split into separate files by OpenAPI tag.
  final bool splitByTags;

  /// Whether a version segment is inferred from each operation path.
  final bool extractVersionFromUrl;

  /// Whether files previously generated but no longer needed are removed.
  final bool cleanStaleFiles;

  /// Whether files whose generated content is unchanged are left untouched.
  final bool skipIfUnchanged;

  /// Path to the manifest used to track generated files.
  final String manifestPath;
}

/// Groups API, model, formatting, preset, and mapping configuration.
class GenerationConfig {
  /// Creates a generation configuration.
  const GenerationConfig({
    required this.preset,
    required this.api,
    required this.models,
    required this.formatting,
    this.mappings = const GenerationMappingsConfig(),
  });

  /// The compatibility preset applied to generated code.
  final GeneratorPreset preset;

  /// API client generation settings.
  final ApiGenerationConfig api;

  /// Model generation settings.
  final ModelGenerationConfig models;

  /// Post-generation formatting and build settings.
  final FormattingConfig formatting;

  /// Explicit naming and Dart type overrides.
  final GenerationMappingsConfig mappings;
}

/// Maps an OpenAPI schema or primitive to an existing Dart type.
class DartTypeMapping {
  /// Creates a Dart type mapping with an optional import URI.
  const DartTypeMapping({required this.dartType, this.import});

  /// The Dart type expression used in generated declarations.
  final String dartType;

  /// An optional import URI required by [dartType].
  final String? import;
}

/// Explicit naming, schema, primitive type, and import mappings.
class GenerationMappingsConfig {
  /// Creates mapping overrides.
  const GenerationMappingsConfig({
    this.models = const <String, String>{},
    this.properties = const <String, Map<String, String>>{},
    this.parameters = const <String, Map<String, String>>{},
    this.operations = const <String, String>{},
    this.schemas = const <String, DartTypeMapping>{},
    this.types = const <String, DartTypeMapping>{},
    this.imports = const <String, String>{},
  });

  /// Maps OpenAPI schema names to generated Dart class names.
  final Map<String, String> models;

  /// Maps property names by their containing OpenAPI schema name.
  final Map<String, Map<String, String>> properties;

  /// Maps parameter names by operation ID.
  final Map<String, Map<String, String>> parameters;

  /// Maps operation IDs to generated Dart method names.
  final Map<String, String> operations;

  /// Maps OpenAPI schema names to existing Dart types.
  final Map<String, DartTypeMapping> schemas;

  /// Maps OpenAPI primitive or format keys to Dart types.
  final Map<String, DartTypeMapping> types;

  /// Adds explicit imports keyed by an arbitrary stable identifier.
  final Map<String, String> imports;
}

/// Controls Retrofit API client generation.
class ApiGenerationConfig {
  /// Creates API client generation settings.
  const ApiGenerationConfig({
    required this.enabled,
    required this.useRetrofit,
    required this.cancelTokenSupport,
    required this.client,
    required this.responseWrapper,
    this.responseMetadataMode = ResponseMetadataMode.body,
    this.binaryResponseMode = BinaryResponseMode.bytes,
  });

  /// Whether API client generation is enabled.
  final bool enabled;

  /// Whether generated clients use Retrofit annotations.
  final bool useRetrofit;

  /// Whether generated methods accept Dio `CancelToken` parameters.
  final bool cancelTokenSupport;

  /// Generated client class and filename settings.
  final ClientConfig client;

  /// Successful response wrapper settings.
  final ResponseWrapperConfig responseWrapper;

  /// Whether generated methods return bodies or HTTP response metadata.
  final ResponseMetadataMode responseMetadataMode;

  /// How binary response bodies are represented in Dart.
  final BinaryResponseMode binaryResponseMode;
}

/// Names the generated API client class and file.
class ClientConfig {
  /// Creates generated API client naming settings.
  const ClientConfig({required this.className, required this.fileName});

  /// The generated Retrofit client class name.
  final String className;

  /// The generated Retrofit client filename.
  final String fileName;
}

/// Configures successful response payload wrapping.
class ResponseWrapperConfig {
  /// Creates response wrapper settings.
  const ResponseWrapperConfig({
    required this.mode,
    required this.successDataField,
    required this.detectStandardEnvelope,
    this.externalImport,
    this.externalClassName,
  });

  /// The response wrapping strategy.
  final ResponseWrapperMode mode;

  /// The envelope property containing the successful payload.
  final String successDataField;

  /// Whether common response envelopes are detected automatically.
  final bool detectStandardEnvelope;

  /// Import URI for the external generic wrapper, when configured.
  final String? externalImport;

  /// Class name of the external generic wrapper, when configured.
  final String? externalClassName;
}

/// Controls Freezed and JSON-serializable model generation.
class ModelGenerationConfig {
  /// Creates model generation settings.
  const ModelGenerationConfig({
    required this.enabled,
    required this.classPrefix,
    required this.defaultNonNullableListToEmpty,
    required this.jsonSerializable,
    this.enumMappings = const <String, Map<Object, EnumValueMapping>>{},
    this.enumUnknownFallback = false,
  });

  /// Whether model generation is enabled.
  final bool enabled;

  /// Prefix added to generated model class names.
  final String classPrefix;

  /// Whether absent non-nullable list properties default to an empty list.
  final bool defaultNonNullableListToEmpty;

  /// JSON serialization annotation settings.
  final JsonSerializableConfig jsonSerializable;

  /// Per-schema mappings from wire enum values to generated enum members.
  final Map<String, Map<Object, EnumValueMapping>> enumMappings;

  /// Whether generated enums contain a fallback for unknown wire values.
  final bool enumUnknownFallback;
}

/// Controls generated `JsonSerializable` annotation options.
class JsonSerializableConfig {
  /// Creates JSON serialization settings.
  const JsonSerializableConfig({
    required this.checked,
    required this.explicitToJson,
    required this.includeIfNull,
  });

  /// Whether generated decoding uses checked conversion.
  final bool checked;

  /// Whether nested objects are serialized by calling their `toJson` methods.
  final bool explicitToJson;

  /// Whether null-valued fields are included in serialized JSON.
  final bool includeIfNull;
}

/// Controls formatter, fixer, and `build_runner` execution.
class FormattingConfig {
  /// Creates post-generation tool settings.
  const FormattingConfig({
    required this.runDartFormat,
    required this.runDartFix,
    this.runBuildRunner = false,
    this.buildRunnerMode = BuildRunnerMode.build,
    this.deleteConflictingOutputs = true,
  });

  /// Whether `dart format` runs on changed generated files.
  final bool runDartFormat;

  /// Whether `dart fix --apply` runs on changed generated files.
  final bool runDartFix;

  /// Whether `build_runner` starts after generation.
  final bool runBuildRunner;

  /// The `build_runner` command mode.
  final BuildRunnerMode buildRunnerMode;

  /// Whether conflicting generated outputs may be deleted by `build_runner`.
  final bool deleteConflictingOutputs;
}

/// Loads YAML files into resolved [KoiSwaggerConfig] objects.
///
/// Prefer [KoiSwaggerConfig.load] in application code. This implementation
/// class is intentionally not exported from the package's primary library.
class KoiSwaggerConfigLoader {
  static const List<String> _defaultNames = <String>[
    'koi_swagger_parser.yaml',
    'koi_swagger_parser.yml',
    'generator_config.yaml',
    'generator_config.yml',
  ];

  /// Loads and validates a configuration from [configPath].
  static Future<KoiSwaggerConfig> load({
    String? configPath,
    String? workingDirectory,
  }) async {
    final invocationCwd = p.normalize(
      workingDirectory ?? Directory.current.path,
    );
    final resolvedConfig = configPath == null
        ? _findConfigFile(invocationCwd)
        : _resolvePath(configPath, invocationCwd);
    final configDir = resolvedConfig == null
        ? invocationCwd
        : p.dirname(resolvedConfig);
    final projectDir = workingDirectory == null && resolvedConfig != null
        ? configDir
        : invocationCwd;
    final rawConfig = resolvedConfig == null
        ? <String, dynamic>{}
        : await _readConfigFile(resolvedConfig);
    final diagnostics = KoiDiagnosticBag();
    final diagnosticSource = resolvedConfig ?? '<default-config>';
    _validateKnownConfigKeys(rawConfig, diagnostics, source: diagnosticSource);

    final output = _configSection(
      rawConfig['output'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.output',
    );
    final input = _configSection(
      rawConfig['input'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.input',
    );
    final generation = _configSection(
      rawConfig['generation'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation',
    );
    final preset = _configSection(
      generation?['preset'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.preset',
    );
    final api = _configSection(
      generation?['api'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.api',
    );
    final models = _configSection(
      generation?['models'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.models',
    );
    final formatting = _configSection(
      rawConfig['formatting'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.formatting',
    );
    final mappings = _configSection(
      generation?['mappings'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.mappings',
    );
    final responseWrapper = _configSection(
      api?['response_wrapper'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.api.response_wrapper',
    );
    final externalGeneric = _configSection(
      responseWrapper?['external_generic'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.api.response_wrapper.external_generic',
    );
    final client = _configSection(
      api?['client'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.api.client',
    );
    final jsonSerializable = _configSection(
      models?['json_serializable'],
      diagnostics,
      source: diagnosticSource,
      location: r'$.generation.models.json_serializable',
    );
    _validateScalarConfigTypes(
      output: output,
      input: input,
      preset: preset,
      api: api,
      models: models,
      formatting: formatting,
      responseWrapper: responseWrapper,
      externalGeneric: externalGeneric,
      client: client,
      jsonSerializable: jsonSerializable,
      diagnostics: diagnostics,
      source: diagnosticSource,
    );
    diagnostics.throwIfErrors(message: 'Configuration type validation failed.');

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
    final manifestPath = _resolvePath(
      output?['manifest_path'] as String? ??
          p.join(
            projectDir,
            '.dart_tool',
            'koi_swagger_parser',
            'manifest.json',
          ),
      configDir,
    );

    final legacyBaseResultImport = api?['base_result_import'] as String?;
    final wrapperMode = _parseWrapperMode(
      responseWrapper?['mode'] as String?,
      legacyBaseResultImport: legacyBaseResultImport,
      diagnostics: diagnostics,
      source: diagnosticSource,
    );
    final apiEnabled = api?['enabled'] as bool? ?? true;
    final modelsEnabled = models?['enabled'] as bool? ?? true;
    final enumMappings = _parseEnumMappings(
      models,
      diagnostics,
      source: diagnosticSource,
    );
    final enumUnknownFallback =
        models?['enum_unknown_fallback'] as bool? ??
        models?['enum_unknown_default_case'] as bool? ??
        false;
    final swaggerUrls = _parseSwaggerUrls(input, configDir);
    if (swaggerUrls.isEmpty) {
      diagnostics.error(
        'config.missing_sources',
        'input.swagger_urls must contain at least one enabled OpenAPI document '
            'source.',
        source: diagnosticSource,
        location: r'$.input.swagger_urls',
      );
    }
    final resolvedPreset = _resolvePreset(
      preset?['name'] as String?,
      diagnostics,
      source: diagnosticSource,
    );
    final generationMappings = _parseGenerationMappings(
      mappings,
      diagnostics,
      source: diagnosticSource,
    );
    final responseMetadataMode = _parseResponseMetadataMode(
      api?['response_mode'] as String?,
      diagnostics: diagnostics,
      source: diagnosticSource,
    );
    final binaryResponseMode = _parseBinaryResponseMode(
      api?['binary_response_mode'] as String?,
      diagnostics: diagnostics,
      source: diagnosticSource,
    );
    final buildRunnerMode = _parseBuildRunnerMode(
      formatting?['build_runner_mode'] as String?,
      diagnostics: diagnostics,
      source: diagnosticSource,
    );

    _validateConfigCombination(
      apiEnabled: apiEnabled,
      modelsEnabled: modelsEnabled,
      useRetrofit: api?['use_retrofit'] as bool? ?? true,
      wrapperMode: wrapperMode,
      externalImport:
          externalGeneric?['import'] as String? ?? legacyBaseResultImport,
      includedTags: _stringList(output?['included_tags']),
      excludedTags: _stringList(output?['excluded_tags']),
      includedPaths: _stringList(output?['included_paths']),
      excludedPaths: _stringList(output?['excluded_paths']),
      includedOperations: _stringList(output?['included_operations']),
      excludedOperations: _stringList(output?['excluded_operations']),
      includedModels: _stringList(output?['included_models']),
      excludedModels: _stringList(output?['excluded_models']),
      diagnostics: diagnostics,
      source: diagnosticSource,
    );
    diagnostics.throwIfErrors(message: 'Configuration validation failed.');

    return KoiSwaggerConfig(
      configPath: resolvedConfig,
      workingDirectory: projectDir,
      input: InputConfig(swaggerUrls: swaggerUrls),
      output: OutputConfig(
        baseDir: baseDir,
        apiDir: apiDir,
        modelsDir: modelsDir,
        includedTags: _stringList(output?['included_tags']),
        excludedTags: _stringList(output?['excluded_tags']),
        includedPaths: _stringList(output?['included_paths']),
        excludedPaths: _stringList(output?['excluded_paths']),
        includedOperations: _stringList(output?['included_operations']),
        excludedOperations: _stringList(output?['excluded_operations']),
        includedModels: _stringList(output?['included_models']),
        excludedModels: _stringList(output?['excluded_models']),
        splitByTags: output?['split_by_tags'] as bool? ?? true,
        extractVersionFromUrl:
            output?['extract_version_from_url'] as bool? ?? false,
        cleanStaleFiles: output?['clean_stale_files'] as bool? ?? true,
        skipIfUnchanged: output?['skip_if_unchanged'] as bool? ?? true,
        manifestPath: manifestPath,
      ),
      generation: GenerationConfig(
        preset: resolvedPreset,
        api: ApiGenerationConfig(
          enabled: apiEnabled,
          useRetrofit: api?['use_retrofit'] as bool? ?? true,
          cancelTokenSupport: api?['cancel_token_support'] as bool? ?? false,
          responseMetadataMode: responseMetadataMode,
          binaryResponseMode: binaryResponseMode,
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
          enabled: modelsEnabled,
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
          enumMappings: enumMappings,
          enumUnknownFallback: enumUnknownFallback,
        ),
        formatting: FormattingConfig(
          runDartFormat: formatting?['run_dart_format'] as bool? ?? true,
          runDartFix: formatting?['run_dart_fix'] as bool? ?? false,
          runBuildRunner: formatting?['run_build_runner'] as bool? ?? false,
          buildRunnerMode: buildRunnerMode,
          deleteConflictingOutputs:
              formatting?['delete_conflicting_outputs'] as bool? ?? true,
        ),
        mappings: generationMappings,
      ),
      diagnostics: diagnostics.diagnostics,
    );
  }

  static Future<Map<String, dynamic>> _readConfigFile(String path) async {
    final file = File(path);
    final exists = file.existsSync();
    if (exists == false) {
      throw FileSystemException('Configuration file does not exist.', path);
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

  static void _validateScalarConfigTypes({
    required Map<String, dynamic>? output,
    required Map<String, dynamic>? input,
    required Map<String, dynamic>? preset,
    required Map<String, dynamic>? api,
    required Map<String, dynamic>? models,
    required Map<String, dynamic>? formatting,
    required Map<String, dynamic>? responseWrapper,
    required Map<String, dynamic>? externalGeneric,
    required Map<String, dynamic>? client,
    required Map<String, dynamic>? jsonSerializable,
    required KoiDiagnosticBag diagnostics,
    required String source,
  }) {
    void checkString(
      Map<String, dynamic>? section,
      String key,
      String location,
    ) {
      final value = section?[key];
      if (value != null && value is! String) {
        diagnostics.error(
          'config.invalid_string',
          'The configuration value must be a string.',
          source: source,
          location: '$location.$key',
        );
      }
    }

    void checkBool(Map<String, dynamic>? section, String key, String location) {
      final value = section?[key];
      if (value != null && value is! bool) {
        diagnostics.error(
          'config.invalid_boolean',
          'The configuration value must be a boolean.',
          source: source,
          location: '$location.$key',
        );
      }
    }

    void checkStringList(
      Map<String, dynamic>? section,
      String key,
      String location,
    ) {
      final value = section?[key];
      if (value == null) {
        return;
      }
      if (value is! List) {
        diagnostics.error(
          'config.invalid_string_list',
          'The configuration value must be a list of strings.',
          source: source,
          location: '$location.$key',
        );
        return;
      }
      for (var index = 0; index < value.length; index += 1) {
        if (value[index] is! String) {
          diagnostics.error(
            'config.invalid_string_list_item',
            'Each list item must be a string.',
            source: source,
            location: '$location.$key[$index]',
          );
        }
      }
    }

    for (final key in const <String>[
      'base_dir',
      'api_dir',
      'models_dir',
      'manifest_path',
    ]) {
      checkString(output, key, r'$.output');
    }
    for (final key in const <String>[
      'included_tags',
      'excluded_tags',
      'included_paths',
      'excluded_paths',
      'included_operations',
      'excluded_operations',
      'included_models',
      'excluded_models',
    ]) {
      checkStringList(output, key, r'$.output');
      final patterns = _stringList(output?[key]);
      _validateFilterPatterns(
        patterns,
        diagnostics,
        source: source,
        location: '\$.output.$key',
      );
    }
    for (final key in const <String>[
      'split_by_tags',
      'extract_version_from_url',
      'clean_stale_files',
      'skip_if_unchanged',
    ]) {
      checkBool(output, key, r'$.output');
    }
    checkString(preset, 'name', r'$.generation.preset');
    for (final key in const <String>[
      'base_result_import',
      'response_mode',
      'binary_response_mode',
    ]) {
      checkString(api, key, r'$.generation.api');
    }
    for (final key in const <String>[
      'enabled',
      'use_retrofit',
      'cancel_token_support',
    ]) {
      checkBool(api, key, r'$.generation.api');
    }
    checkString(client, 'class_name', r'$.generation.api.client');
    checkString(client, 'file_name', r'$.generation.api.client');
    checkString(responseWrapper, 'mode', r'$.generation.api.response_wrapper');
    checkString(
      responseWrapper,
      'success_data_field',
      r'$.generation.api.response_wrapper',
    );
    checkBool(
      responseWrapper,
      'detect_standard_envelope',
      r'$.generation.api.response_wrapper',
    );
    checkString(
      externalGeneric,
      'import',
      r'$.generation.api.response_wrapper.external_generic',
    );
    checkString(
      externalGeneric,
      'class_name',
      r'$.generation.api.response_wrapper.external_generic',
    );
    checkString(models, 'class_prefix', r'$.generation.models');
    for (final key in const <String>[
      'enabled',
      'default_non_nullable_list_to_empty',
      'enum_unknown_fallback',
      'enum_unknown_default_case',
    ]) {
      checkBool(models, key, r'$.generation.models');
    }
    for (final key in const <String>[
      'checked',
      'explicit_to_json',
      'include_if_null',
    ]) {
      checkBool(
        jsonSerializable,
        key,
        r'$.generation.models.json_serializable',
      );
    }
    checkString(formatting, 'build_runner_mode', r'$.formatting');
    for (final key in const <String>[
      'run_dart_format',
      'run_dart_fix',
      'run_build_runner',
      'delete_conflicting_outputs',
    ]) {
      checkBool(formatting, key, r'$.formatting');
    }

    final rawSources = input?['swagger_urls'];
    if (rawSources != null && rawSources is! List) {
      diagnostics.error(
        'config.invalid_sources',
        'input.swagger_urls must be a list of strings or source objects.',
        source: source,
        location: r'$.input.swagger_urls',
      );
    } else if (rawSources is List) {
      for (var index = 0; index < rawSources.length; index += 1) {
        final item = rawSources[index];
        if (item is String) {
          continue;
        }
        if (item is! Map) {
          diagnostics.error(
            'config.invalid_source_entry',
            'A document source must be a path or URL string, or an object '
                'containing a url field.',
            source: source,
            location: '\$.input.swagger_urls[$index]',
          );
          continue;
        }
        if (item['url'] is! String) {
          diagnostics.error(
            'config.invalid_source_url',
            'A document source object must contain a string url field.',
            source: source,
            location: '\$.input.swagger_urls[$index].url',
          );
        }
        if (item['enabled'] != null && item['enabled'] is! bool) {
          diagnostics.error(
            'config.invalid_boolean',
            'The configuration value must be a boolean.',
            source: source,
            location: '\$.input.swagger_urls[$index].enabled',
          );
        }
      }
    }
  }

  static Map<String, dynamic>? _configSection(
    dynamic value,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (value == null) {
      return null;
    }
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map) {
      return value.cast<String, dynamic>();
    }
    diagnostics.error(
      'config.invalid_section',
      'The configuration section must be an object.',
      source: source,
      location: location,
    );
    return null;
  }

  static void _validateKnownConfigKeys(
    Map<String, dynamic> rawConfig,
    KoiDiagnosticBag diagnostics, {
    required String source,
  }) {
    void check(dynamic value, Set<String> known, String location) {
      if (value is! Map) {
        return;
      }
      for (final key in value.keys.map((key) => key.toString())) {
        if (!known.contains(key)) {
          diagnostics.warning(
            'config.unknown_key',
            'Unknown configuration key `$key`; this version ignores it.',
            source: source,
            location: '$location.$key',
          );
        }
      }
    }

    check(rawConfig, const <String>{
      'input',
      'output',
      'generation',
      'formatting',
    }, r'$');
    check(rawConfig['input'], const <String>{'swagger_urls'}, r'$.input');
    check(rawConfig['output'], const <String>{
      'base_dir',
      'api_dir',
      'models_dir',
      'included_tags',
      'excluded_tags',
      'included_paths',
      'excluded_paths',
      'included_operations',
      'excluded_operations',
      'included_models',
      'excluded_models',
      'split_by_tags',
      'extract_version_from_url',
      'clean_stale_files',
      'skip_if_unchanged',
      'manifest_path',
    }, r'$.output');
    check(rawConfig['generation'], const <String>{
      'preset',
      'api',
      'models',
      'mappings',
    }, r'$.generation');

    final generation = rawConfig['generation'];
    if (generation is Map) {
      check(generation['preset'], const <String>{
        'name',
      }, r'$.generation.preset');
      check(generation['api'], const <String>{
        'enabled',
        'use_retrofit',
        'cancel_token_support',
        'base_result_import',
        'response_mode',
        'binary_response_mode',
        'client',
        'response_wrapper',
      }, r'$.generation.api');
      check(generation['models'], const <String>{
        'enabled',
        'class_prefix',
        'default_non_nullable_list_to_empty',
        'json_serializable',
        'enum_mappings',
        'enum_key_mappings',
        'enum_unknown_fallback',
        'enum_unknown_default_case',
      }, r'$.generation.models');

      final api = generation['api'];
      if (api is Map) {
        check(api['client'], const <String>{
          'class_name',
          'file_name',
        }, r'$.generation.api.client');
        check(api['response_wrapper'], const <String>{
          'mode',
          'success_data_field',
          'detect_standard_envelope',
          'external_generic',
        }, r'$.generation.api.response_wrapper');
        final responseWrapper = api['response_wrapper'];
        if (responseWrapper is Map) {
          check(
            responseWrapper['external_generic'],
            const <String>{'import', 'class_name'},
            r'$.generation.api.response_wrapper.external_generic',
          );
        }
      }

      final models = generation['models'];
      if (models is Map) {
        check(models['json_serializable'], const <String>{
          'checked',
          'explicit_to_json',
          'include_if_null',
        }, r'$.generation.models.json_serializable');
      }
      check(generation['mappings'], const <String>{
        'models',
        'properties',
        'parameters',
        'operations',
        'schemas',
        'types',
        'imports',
      }, r'$.generation.mappings');
    }
    check(rawConfig['formatting'], const <String>{
      'run_dart_format',
      'run_dart_fix',
      'run_build_runner',
      'build_runner_mode',
      'delete_conflicting_outputs',
    }, r'$.formatting');
  }

  static GenerationMappingsConfig _parseGenerationMappings(
    Map<String, dynamic>? mappings,
    KoiDiagnosticBag diagnostics, {
    required String source,
  }) {
    final models = _parseStringMapping(
      mappings?['models'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.models',
    );
    final properties = _parseNestedStringMapping(
      mappings?['properties'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.properties',
    );
    final parameters = _parseNestedStringMapping(
      mappings?['parameters'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.parameters',
    );
    final operations = _parseStringMapping(
      mappings?['operations'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.operations',
    );
    final schemas = _parseDartTypeMappings(
      mappings?['schemas'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.schemas',
    );
    final types = _parseDartTypeMappings(
      mappings?['types'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.types',
    );
    final imports = _parseStringMapping(
      mappings?['imports'],
      diagnostics,
      source: source,
      location: r'$.generation.mappings.imports',
    );

    _validateUniqueMappingTargets(
      models,
      diagnostics,
      source: source,
      location: r'$.generation.mappings.models',
    );
    _validateUniqueMappingTargets(
      operations,
      diagnostics,
      source: source,
      location: r'$.generation.mappings.operations',
    );
    for (final entry in properties.entries) {
      _validateUniqueMappingTargets(
        entry.value,
        diagnostics,
        source: source,
        location: '\$.generation.mappings.properties.${entry.key}',
      );
    }
    for (final entry in parameters.entries) {
      _validateUniqueMappingTargets(
        entry.value,
        diagnostics,
        source: source,
        location: '\$.generation.mappings.parameters.${entry.key}',
      );
    }
    final overlap = models.keys.toSet().intersection(schemas.keys.toSet());
    for (final schemaName in overlap) {
      diagnostics.error(
        'config.conflicting_schema_mapping',
        'Schema `$schemaName` cannot have both a model rename and an external '
            'schema type mapping.',
        source: source,
        location: '\$.generation.mappings.schemas.$schemaName',
      );
    }
    final importsByDartType = <String, String>{...imports};
    for (final mapping in <DartTypeMapping>[
      ...schemas.values,
      ...types.values,
    ]) {
      final mappingImport = mapping.import;
      if (mappingImport == null) {
        continue;
      }
      final previous = importsByDartType[mapping.dartType];
      if (previous != null && previous != mappingImport) {
        diagnostics.error(
          'config.import_mapping_conflict',
          'Dart type `${mapping.dartType}` is mapped from both `$previous` and '
              '`$mappingImport`.',
          source: source,
          location: r'$.generation.mappings',
        );
      } else {
        importsByDartType[mapping.dartType] = mappingImport;
      }
    }

    return GenerationMappingsConfig(
      models: Map<String, String>.unmodifiable(models),
      properties: Map<String, Map<String, String>>.unmodifiable(
        properties.map(
          (key, value) =>
              MapEntry(key, Map<String, String>.unmodifiable(value)),
        ),
      ),
      parameters: Map<String, Map<String, String>>.unmodifiable(
        parameters.map(
          (key, value) =>
              MapEntry(key, Map<String, String>.unmodifiable(value)),
        ),
      ),
      operations: Map<String, String>.unmodifiable(operations),
      schemas: Map<String, DartTypeMapping>.unmodifiable(schemas),
      types: Map<String, DartTypeMapping>.unmodifiable(types),
      imports: Map<String, String>.unmodifiable(imports),
    );
  }

  static Map<String, String> _parseStringMapping(
    dynamic rawMapping,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (rawMapping == null) {
      return <String, String>{};
    }
    if (rawMapping is! Map) {
      diagnostics.error(
        'config.invalid_mapping',
        'The mapping configuration must be an object.',
        source: source,
        location: location,
      );
      return <String, String>{};
    }
    final result = <String, String>{};
    for (final entry in rawMapping.entries) {
      final key = entry.key.toString().trim();
      final value = entry.value?.toString().trim();
      if (key.isEmpty || value == null || value.isEmpty) {
        diagnostics.error(
          'config.invalid_mapping_entry',
          'Mapping keys and values must be non-empty strings.',
          source: source,
          location: '$location.${entry.key}',
        );
        continue;
      }
      result[key] = value;
    }
    return result;
  }

  static Map<String, Map<String, String>> _parseNestedStringMapping(
    dynamic rawMapping,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (rawMapping == null) {
      return <String, Map<String, String>>{};
    }
    if (rawMapping is! Map) {
      diagnostics.error(
        'config.invalid_nested_mapping',
        'The nested mapping configuration must be an object.',
        source: source,
        location: location,
      );
      return <String, Map<String, String>>{};
    }
    return <String, Map<String, String>>{
      for (final entry in rawMapping.entries)
        entry.key.toString(): _parseStringMapping(
          entry.value,
          diagnostics,
          source: source,
          location: '$location.${entry.key}',
        ),
    };
  }

  static Map<String, DartTypeMapping> _parseDartTypeMappings(
    dynamic rawMapping,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (rawMapping == null) {
      return <String, DartTypeMapping>{};
    }
    if (rawMapping is! Map) {
      diagnostics.error(
        'config.invalid_type_mapping',
        'The type mapping must be an object.',
        source: source,
        location: location,
      );
      return <String, DartTypeMapping>{};
    }
    final result = <String, DartTypeMapping>{};
    for (final entry in rawMapping.entries) {
      final key = entry.key.toString().trim();
      final rawValue = entry.value;
      String? dartType;
      String? import;
      if (rawValue is String) {
        dartType = rawValue.trim();
      } else if (rawValue is Map) {
        dartType =
            rawValue['type']?.toString().trim() ??
            rawValue['dart_type']?.toString().trim();
        import = rawValue['import']?.toString().trim();
      }
      if (key.isEmpty || dartType == null || dartType.isEmpty) {
        diagnostics.error(
          'config.invalid_type_mapping_entry',
          'The type mapping must provide a non-empty Dart `type`.',
          source: source,
          location: '$location.${entry.key}',
        );
        continue;
      }
      result[key] = DartTypeMapping(
        dartType: dartType,
        import: import == null || import.isEmpty ? null : import,
      );
    }
    return result;
  }

  static void _validateUniqueMappingTargets(
    Map<String, String> mappings,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    final owners = <String, String>{};
    for (final entry in mappings.entries) {
      final previous = owners[entry.value];
      if (previous != null && previous != entry.key) {
        diagnostics.error(
          'config.mapping_target_collision',
          'Mappings `${entry.key}` and `$previous` both use target name '
              '`${entry.value}`.',
          source: source,
          location: '$location.${entry.key}',
        );
      } else {
        owners[entry.value] = entry.key;
      }
    }
  }

  static Map<String, Map<Object, EnumValueMapping>> _parseEnumMappings(
    Map<String, dynamic>? models,
    KoiDiagnosticBag diagnostics, {
    required String source,
  }) {
    final result = <String, Map<Object, EnumValueMapping>>{};

    void mergeSource(String key) {
      final rawSource = models?[key];
      if (rawSource == null) {
        return;
      }
      if (rawSource is! Map) {
        diagnostics.error(
          'config.invalid_enum_mappings',
          '`$key` must be an object keyed by enum schema name.',
          source: source,
          location: r'$.generation.models.' + key,
        );
        return;
      }

      for (final entry in rawSource.entries) {
        final enumName = entry.key.toString().trim();
        if (enumName.isEmpty) {
          diagnostics.error(
            'config.invalid_enum_name',
            'An enum mapping name cannot be empty.',
            source: source,
            location: '\$.generation.models.$key',
          );
          continue;
        }
        final location = '\$.generation.models.$key.${entry.key}';
        final parsed = _parseEnumValueMappings(
          entry.value,
          diagnostics,
          source: source,
          location: location,
        );
        if (parsed.isEmpty) {
          continue;
        }
        final target = result.putIfAbsent(
          enumName,
          () => <Object, EnumValueMapping>{},
        );
        for (final mapping in parsed.entries) {
          if (target.containsKey(mapping.key)) {
            diagnostics.warning(
              'config.enum_mapping_overridden',
              'The `$key` mapping overrides the mapping for value '
                  '`${mapping.key}` in enum `$enumName`.',
              source: source,
              location: location,
            );
          }
          target[mapping.key] = mapping.value;
        }
      }
    }

    // Merge legacy fields first so newer fields predictably win conflicts.
    mergeSource('enum_key_mappings');
    mergeSource('enum_mappings');

    return Map<String, Map<Object, EnumValueMapping>>.unmodifiable(
      result.map(
        (name, mappings) => MapEntry(
          name,
          Map<Object, EnumValueMapping>.unmodifiable(mappings),
        ),
      ),
    );
  }

  static Map<Object, EnumValueMapping> _parseEnumValueMappings(
    dynamic rawMappings,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (rawMappings is Map && rawMappings['values'] != null) {
      rawMappings = rawMappings['values'];
    }

    final result = <Object, EnumValueMapping>{};

    void addMapping(dynamic value, dynamic rawName, dynamic rawDescription) {
      final name = rawName?.toString().trim();
      if (value == null || name == null || name.isEmpty) {
        diagnostics.error(
          'config.invalid_enum_mapping',
          'Each enum mapping must contain non-empty `value` and `name` fields.',
          source: source,
          location: location,
        );
        return;
      }
      final key = value as Object;
      if (result.containsKey(key)) {
        diagnostics.warning(
          'config.duplicate_enum_mapping',
          'Enum value `$value` has duplicate mappings; the last mapping wins.',
          source: source,
          location: location,
        );
      }
      result[key] = EnumValueMapping(
        name: name,
        description: rawDescription?.toString(),
      );
    }

    if (rawMappings is List) {
      for (var index = 0; index < rawMappings.length; index += 1) {
        final mapping = rawMappings[index];
        if (mapping is! Map) {
          diagnostics.error(
            'config.invalid_enum_mapping',
            'Each enum mapping list item must be an object.',
            source: source,
            location: '$location[$index]',
          );
          continue;
        }
        addMapping(mapping['value'], mapping['name'], mapping['description']);
      }
      return result;
    }

    if (rawMappings is Map) {
      for (final entry in rawMappings.entries) {
        final mapping = entry.value;
        if (mapping is String) {
          addMapping(entry.key, mapping, null);
          continue;
        }
        if (mapping is Map) {
          addMapping(
            mapping.containsKey('value') ? mapping['value'] : entry.key,
            mapping['name'],
            mapping['description'],
          );
          continue;
        }
        diagnostics.error(
          'config.invalid_enum_mapping',
          'The mapping for enum value `${entry.key}` must be a name string or '
              'an object.',
          source: source,
          location: '$location.${entry.key}',
        );
      }
      return result;
    }

    diagnostics.error(
      'config.invalid_enum_mappings',
      'An enum mapping must be a list or an object.',
      source: source,
      location: location,
    );
    return result;
  }

  static void _validateConfigCombination({
    required bool apiEnabled,
    required bool modelsEnabled,
    required bool useRetrofit,
    required ResponseWrapperMode wrapperMode,
    required String? externalImport,
    required List<String>? includedTags,
    required List<String>? excludedTags,
    required List<String>? includedPaths,
    required List<String>? excludedPaths,
    required List<String>? includedOperations,
    required List<String>? excludedOperations,
    required List<String>? includedModels,
    required List<String>? excludedModels,
    required KoiDiagnosticBag diagnostics,
    required String source,
  }) {
    if (!apiEnabled && !modelsEnabled) {
      diagnostics.error(
        'config.no_outputs_enabled',
        'generation.api.enabled and generation.models.enabled cannot both be '
            'false.',
        source: source,
        location: r'$.generation',
      );
    }
    if (apiEnabled && !modelsEnabled) {
      diagnostics.error(
        'config.api_requires_models',
        'The current Retrofit renderer depends on api_models.dart, so model '
            'generation cannot be disabled while API generation is enabled.',
        source: source,
        location: r'$.generation.models.enabled',
      );
    }
    if (apiEnabled && !useRetrofit) {
      diagnostics.error(
        'config.unsupported_api_renderer',
        'This version only provides a Retrofit API renderer; '
            'generation.api.use_retrofit cannot be false.',
        source: source,
        location: r'$.generation.api.use_retrofit',
      );
    }
    if (apiEnabled &&
        wrapperMode == ResponseWrapperMode.externalGeneric &&
        (externalImport == null || externalImport.trim().isEmpty)) {
      diagnostics.error(
        'config.external_wrapper_import_required',
        'The external_generic response wrapper requires '
            'external_generic.import.',
        source: source,
        location: r'$.generation.api.response_wrapper.external_generic.import',
      );
    }

    final filterPairs = <(String, List<String>?, List<String>?, String)>[
      ('tags', includedTags, excludedTags, 'tag'),
      ('paths', includedPaths, excludedPaths, 'path'),
      ('operations', includedOperations, excludedOperations, 'operation'),
      ('models', includedModels, excludedModels, 'model'),
    ];
    for (final pair in filterPairs) {
      final (key, included, excluded, label) = pair;
      _validateFilterPatterns(
        included,
        diagnostics,
        source: source,
        location: '\$.output.included_$key',
      );
      _validateFilterPatterns(
        excluded,
        diagnostics,
        source: source,
        location: '\$.output.excluded_$key',
      );
      final overlap = (included ?? const <String>[]).toSet().intersection(
        (excluded ?? const <String>[]).toSet(),
      );
      if (overlap.isNotEmpty) {
        diagnostics.warning(
          'config.overlapping_$key',
          'The following $label filters appear in both include and exclude; '
              'exclude takes precedence: ${overlap.toList()..sort()}.',
          source: source,
          location: r'$.output',
        );
      }
    }
  }

  static void _validateFilterPatterns(
    List<String>? patterns,
    KoiDiagnosticBag diagnostics, {
    required String source,
    required String location,
  }) {
    if (patterns == null) {
      return;
    }
    for (var index = 0; index < patterns.length; index += 1) {
      final pattern = patterns[index];
      if (!pattern.startsWith('regex:')) {
        continue;
      }
      final expression = pattern.substring('regex:'.length);
      if (expression.isEmpty) {
        diagnostics.error(
          'config.empty_filter_regex',
          'A `regex:` filter must contain a regular expression.',
          source: source,
          location: '$location[$index]',
        );
        continue;
      }
      try {
        RegExp(expression);
      } on FormatException catch (error) {
        diagnostics.error(
          'config.invalid_filter_regex',
          'Invalid regular expression filter `$pattern`: ${error.message}.',
          source: source,
          location: '$location[$index]',
        );
      }
    }
  }

  static GeneratorPreset _resolvePreset(
    String? rawName,
    KoiDiagnosticBag diagnostics, {
    required String source,
  }) {
    try {
      return GeneratorPresetRegistry.resolve(rawName);
    } on ArgumentError {
      diagnostics.error(
        'config.unknown_preset',
        'Unknown preset `${rawName ?? ''}`.',
        source: source,
        location: r'$.generation.preset.name',
      );
      return GeneratorPresetRegistry.koiFlutter;
    }
  }

  static ResponseWrapperMode _parseWrapperMode(
    String? rawMode, {
    String? legacyBaseResultImport,
    required KoiDiagnosticBag diagnostics,
    required String source,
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
        diagnostics.error(
          'config.unknown_wrapper_mode',
          'Unknown response wrapper mode `$rawMode`.',
          source: source,
          location: r'$.generation.api.response_wrapper.mode',
        );
        return ResponseWrapperMode.passthrough;
    }
  }

  static ResponseMetadataMode _parseResponseMetadataMode(
    String? rawMode, {
    required KoiDiagnosticBag diagnostics,
    required String source,
  }) {
    switch (rawMode?.trim()) {
      case null:
      case '':
      case 'body':
        return ResponseMetadataMode.body;
      case 'http_response':
        return ResponseMetadataMode.httpResponse;
      default:
        diagnostics.error(
          'config.unknown_response_mode',
          'Unknown response_mode `$rawMode`; expected body or http_response.',
          source: source,
          location: r'$.generation.api.response_mode',
        );
        return ResponseMetadataMode.body;
    }
  }

  static BinaryResponseMode _parseBinaryResponseMode(
    String? rawMode, {
    required KoiDiagnosticBag diagnostics,
    required String source,
  }) {
    switch (rawMode?.trim()) {
      case null:
      case '':
      case 'bytes':
        return BinaryResponseMode.bytes;
      case 'stream':
        return BinaryResponseMode.stream;
      default:
        diagnostics.error(
          'config.unknown_binary_response_mode',
          'Unknown binary_response_mode `$rawMode`; expected bytes or stream.',
          source: source,
          location: r'$.generation.api.binary_response_mode',
        );
        return BinaryResponseMode.bytes;
    }
  }

  static BuildRunnerMode _parseBuildRunnerMode(
    String? rawMode, {
    required KoiDiagnosticBag diagnostics,
    required String source,
  }) {
    switch (rawMode?.trim()) {
      case null:
      case '':
      case 'build':
        return BuildRunnerMode.build;
      case 'watch':
        return BuildRunnerMode.watch;
      default:
        diagnostics.error(
          'config.unknown_build_runner_mode',
          'Unknown build_runner_mode `$rawMode`; expected build or watch.',
          source: source,
          location: r'$.formatting.build_runner_mode',
        );
        return BuildRunnerMode.build;
    }
  }
}
