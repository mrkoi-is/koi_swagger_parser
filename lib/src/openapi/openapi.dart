import '../config/config.dart';
import '../diagnostic/diagnostic.dart';
import '../ir/ir.dart';
import '../preset/preset.dart';
import '../util/utils.dart';
import 'document_merger.dart';
import 'reference_resolver.dart';

/// A normalized OpenAPI document assembled from one or more root sources.
class LoadedOpenApiDocument {
  /// Creates a loaded document and its provenance metadata.
  const LoadedOpenApiDocument({
    required this.document,
    required this.sources,
    this.dependencies = const <String>[],
    this.diagnostics = const <KoiDiagnostic>[],
  });

  /// Merged and reference-resolved OpenAPI document.
  final Map<String, dynamic> document;

  /// Canonical root source paths or URLs in loading order.
  final List<String> sources;

  /// Canonical external documents referenced by the root sources.
  final List<String> dependencies;

  /// Loading, resolution, and merge diagnostics.
  final List<KoiDiagnostic> diagnostics;
}

class _DiscriminatedUnionDescriptor {
  const _DiscriminatedUnionDescriptor({
    required this.discriminatorKey,
    required this.branches,
  });

  final String discriminatorKey;
  final List<_DiscriminatedUnionBranch> branches;
}

class _DiscriminatedUnionBranch {
  const _DiscriminatedUnionBranch({
    required this.refName,
    required this.wireValue,
  });

  final String refName;
  final String wireValue;
}

class _GenericUnionDescriptor {
  const _GenericUnionDescriptor({required this.mode, required this.branches});

  final UnionMode mode;
  final List<_GenericUnionBranch> branches;
}

class _GenericUnionBranch {
  const _GenericUnionBranch({
    required this.schema,
    required this.originalName,
    required this.matchKind,
    required this.requiredProperties,
    required this.allowedValues,
  });

  final Map<String, dynamic> schema;
  final String originalName;
  final UnionMatchKind matchKind;
  final List<String> requiredProperties;
  final List<Object> allowedValues;
}

/// Loads, resolves, and merges configured OpenAPI root documents.
class OpenApiDocumentLoader {
  /// Creates a stateless OpenAPI document loader.
  const OpenApiDocumentLoader();

  /// Loads [sources] in order and merges them into one normalized document.
  Future<LoadedOpenApiDocument> load(List<String> sources) async {
    var merged = <String, dynamic>{};
    final loadedSources = <String>[];
    final dependencies = <String>{};
    final diagnostics = KoiDiagnosticBag();
    final resolver = OpenApiReferenceResolver(diagnostics);
    final merger = OpenApiDocumentMerger(diagnostics);

    for (final source in sources) {
      final resolved = await resolver.resolve(source);
      merged = merged.isEmpty
          ? resolved.document
          : merger.merge(merged, resolved.document, source: resolved.source);
      loadedSources.add(resolved.source);
      dependencies.addAll(resolved.dependencies);
    }
    diagnostics.throwIfErrors(
      message: 'OpenAPI document loading or reference resolution failed.',
    );

    return LoadedOpenApiDocument(
      document: merged,
      sources: loadedSources,
      dependencies: dependencies.toList(growable: false)..sort(),
      diagnostics: diagnostics.diagnostics,
    );
  }
}

/// Validates a normalized OpenAPI document and builds the generator IR.
class OpenApiDocumentParser {
  /// Creates a parser configured by [config].
  OpenApiDocumentParser(this.config);

  static const List<String> _httpMethods = <String>[
    'get',
    'post',
    'put',
    'patch',
    'delete',
    'options',
    'head',
  ];

  /// Configuration controlling filtering, mappings, and generated semantics.
  final KoiSwaggerConfig config;

  late final Map<String, dynamic> _document;
  late final Map<String, dynamic> _schemas;
  late final Map<String, dynamic> _parameters;
  late final Map<String, dynamic> _responses;
  late final Map<String, dynamic> _requestBodies;
  late final Map<String, dynamic> _headers;
  late List<ApiServer> _servers;
  late Map<String, ApiSecurityScheme> _parsedSecuritySchemes;
  late List<ApiSecurityRequirement> _globalSecurity;

  final Map<String, ModelSpec> _models = <String, ModelSpec>{};
  final Map<String, String> _componentClassNames = <String, String>{};
  final Map<String, String> _inlineModelNames = <String, String>{};
  final Set<String> _componentsInProgress = <String>{};
  final Map<String, int> _classNameUsage = <String, int>{};
  final Map<String, int> _operationMethodNameUsage = <String, int>{};
  final Set<String> _reportedDiagnosticKeys = <String>{};
  late KoiDiagnosticBag _diagnostics;
  late String _diagnosticSource;
  String? _sourceVersion;

  /// Parses [loaded] into deterministic models, operations, and diagnostics.
  ParsedApiDocument parse(LoadedOpenApiDocument loaded) {
    _models.clear();
    _componentClassNames.clear();
    _inlineModelNames.clear();
    _componentsInProgress.clear();
    _classNameUsage.clear();
    _operationMethodNameUsage.clear();
    _document = loaded.document;
    _diagnostics = KoiDiagnosticBag();
    for (final diagnostic in loaded.diagnostics) {
      _diagnostics.add(diagnostic);
    }
    _diagnosticSource = loaded.sources.join(', ');
    _reportedDiagnosticKeys.clear();
    _sourceVersion = config.output.extractVersionFromUrl
        ? _extractVersionFromSources(loaded.sources)
        : null;
    _validateDocument();
    _diagnostics.throwIfErrors(message: 'OpenAPI document validation failed.');

    final components =
        (_document['components'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _schemas =
        (components['schemas'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _parameters =
        (components['parameters'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _responses =
        (components['responses'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _requestBodies =
        (components['requestBodies'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _headers =
        (components['headers'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    _servers = _parseServers(_document['servers'], location: r'$.servers');
    _parsedSecuritySchemes = _parseSecuritySchemes(
      components['securitySchemes'],
    );
    _globalSecurity = _parseSecurityRequirements(
      _document['security'],
      location: r'$.security',
    );

    final operations = <ApiOperation>[];
    final pathItems =
        (_document['paths'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final sortedPaths = pathItems.entries.toList()
      ..sort((left, right) => left.key.compareTo(right.key));

    if (config.generation.api.enabled) {
      for (final pathEntry in sortedPaths) {
        if (!_isAllowedPath(pathEntry.key)) {
          continue;
        }
        final pathItem = _asMap(pathEntry.value);
        final sharedParameters = _resolveParameters(pathItem['parameters']);
        final pathServers = _parseServers(
          pathItem['servers'],
          location: '\$.paths.${pathEntry.key}.servers',
        );

        for (final method in _httpMethods) {
          final rawOperation = pathItem[method];
          if (rawOperation is! Map) {
            continue;
          }

          final operation = _parseOperation(
            path: pathEntry.key,
            method: method,
            rawOperation: rawOperation.cast<String, dynamic>(),
            pathLevelParameters: sharedParameters,
            pathLevelServers: pathServers,
          );
          if (operation != null) {
            operations.add(operation);
          }
        }
      }
    }

    if (config.generation.models.enabled) {
      if (config.output.includedModels != null) {
        _includeConfiguredModels();
      } else if (!config.generation.api.enabled) {
        _includeAllModels();
      }
    }

    operations.sort((left, right) {
      final versionCompare = left.version.compareTo(right.version);
      if (versionCompare != 0) {
        return versionCompare;
      }

      final tagCompare = left.tag.compareTo(right.tag);
      if (tagCompare != 0) {
        return tagCompare;
      }

      final pathCompare = left.path.compareTo(right.path);
      if (pathCompare != 0) {
        return pathCompare;
      }

      return left.method.compareTo(right.method);
    });

    final sortedModels = Map<String, ModelSpec>.fromEntries(
      _models.entries.toList()
        ..sort((left, right) => left.key.compareTo(right.key)),
    );
    _diagnostics.throwIfErrors(message: 'OpenAPI document parsing failed.');

    return ParsedApiDocument(
      models: sortedModels,
      operations: operations,
      sourceDocuments: loaded.sources,
      servers: _servers,
      securitySchemes: _parsedSecuritySchemes,
      globalSecurity: _globalSecurity,
      dependencyDocuments: loaded.dependencies,
      diagnostics: _diagnostics.diagnostics,
    );
  }

  ApiOperation? _parseOperation({
    required String path,
    required String method,
    required Map<String, dynamic> rawOperation,
    required List<Map<String, dynamic>> pathLevelParameters,
    required List<ApiServer> pathLevelServers,
  }) {
    final operationId = rawOperation['operationId'] as String?;
    if (!_isAllowedOperation(path, method, operationId)) {
      return null;
    }
    final selectedTag = _selectTag(rawOperation['tags']);
    if (selectedTag == null) {
      return null;
    }

    final version = _sourceVersion ?? _extractVersion(path);
    final mappingKeys = <String>[
      if (operationId != null && operationId.trim().isNotEmpty) operationId,
      '${method.toUpperCase()} $path',
    ];
    final baseMethodName = _mappedOperationMethodName(
      mappingKeys,
      fallback: _buildMethodName(operationId, method, path),
    );
    final methodScope = config.output.splitByTags
        ? '$version:$selectedTag'
        : version;
    final methodUsageKey = '$methodScope:$baseMethodName';
    final methodIndex = (_operationMethodNameUsage[methodUsageKey] ?? 0) + 1;
    _operationMethodNameUsage[methodUsageKey] = methodIndex;
    final methodName = methodIndex == 1
        ? baseMethodName
        : '$baseMethodName$methodIndex';
    if (methodIndex > 1) {
      _diagnostics.warning(
        'openapi.operation_name_collision',
        'Operation mapping produced the duplicate method name '
            '`$baseMethodName`; `${method.toUpperCase()} $path` was renamed '
            'to `$methodName`.',
        source: _diagnosticSource,
        location: '#/paths/$path/$method',
      );
    }
    final operationContext =
        '${toPascalCase(selectedTag)}${toPascalCase(methodName)}';

    final mergedParameters = _mergeParameters(
      pathLevelParameters,
      _resolveParameters(rawOperation['parameters']),
    );

    final usedArgumentNames = <String>{
      'body',
      'cancelToken',
      'cookieHeader',
      'reservedQuery',
    };
    final parameters = <ApiParameter>[];
    for (final rawParameter in mergedParameters) {
      var parameter = _parseParameter(
        rawParameter,
        operationContext: operationContext,
        mappingKeys: mappingKeys,
      );
      final uniqueName = _uniqueOperationArgumentName(
        parameter.name,
        usedArgumentNames,
        operationContext: operationContext,
        wireName: parameter.wireName,
      );
      if (uniqueName != parameter.name) {
        parameter = parameter.withName(uniqueName);
      }
      parameters.add(parameter);
    }

    final requestBody = _parseRequestBody(
      rawOperation['requestBody'],
      operationContext: operationContext,
      usedArgumentNames: usedArgumentNames,
    );

    final parsedResponses = _parseResponses(
      rawOperation['responses'],
      operationContext: operationContext,
    );
    final operationServers = _parseServers(
      rawOperation['servers'],
      location: '#/paths/$path/$method/servers',
    );
    final selectedServers = operationServers.isNotEmpty
        ? operationServers
        : pathLevelServers.isNotEmpty
        ? pathLevelServers
        : _servers;
    final security = rawOperation.containsKey('security')
        ? _parseSecurityRequirements(
            rawOperation['security'],
            location: '#/paths/$path/$method/security',
          )
        : _globalSecurity;

    return ApiOperation(
      path: path,
      method: method.toUpperCase(),
      tag: selectedTag,
      version: version,
      methodName: methodName,
      returnType: parsedResponses.returnType,
      parameters: parameters,
      responses: parsedResponses.responses,
      primaryResponseStatusCode: parsedResponses.primaryStatusCode,
      serverUrl: selectedServers.firstOrNull?.url,
      security: security,
      requestBody: requestBody,
      summary: rawOperation['summary'] as String?,
      description: rawOperation['description'] as String?,
      deprecated: rawOperation['deprecated'] as bool? ?? false,
    );
  }

  String? _selectTag(dynamic rawTags) {
    final tags = rawTags is List
        ? rawTags.map((item) => item.toString()).toList(growable: false)
        : const <String>[];

    if (tags.isEmpty) {
      return _isAllowedTag('default') ? 'default' : null;
    }

    for (final tag in tags) {
      if (_isAllowedTag(tag)) {
        return tag;
      }
    }
    return null;
  }

  bool _isAllowedTag(String tag) {
    final includedTags = config.output.includedTags;
    if (includedTags != null && !matchesAnyPattern(tag, includedTags)) {
      return false;
    }

    final excludedTags = config.output.excludedTags;
    if (matchesAnyPattern(tag, excludedTags)) {
      return false;
    }
    return true;
  }

  bool _isAllowedPath(String path) {
    final included = config.output.includedPaths;
    if (included != null && !matchesAnyPattern(path, included)) {
      return false;
    }
    return !matchesAnyPattern(path, config.output.excludedPaths);
  }

  bool _isAllowedOperation(String path, String method, String? operationId) {
    final operationKey = '${method.toUpperCase()} $path';
    bool matches(List<String>? patterns) {
      return matchesAnyPattern(operationKey, patterns) ||
          (operationId != null && matchesAnyPattern(operationId, patterns));
    }

    final included = config.output.includedOperations;
    if (included != null && !matches(included)) {
      return false;
    }
    return !matches(config.output.excludedOperations);
  }

  void _includeConfiguredModels() {
    final included = config.output.includedModels;
    if (included == null) {
      return;
    }
    final matchedPatterns = <String>{};
    final sortedNames = _schemas.keys.toList(growable: false)..sort();
    for (final name in sortedNames) {
      final mappedName = config.generation.mappings.models[name];
      final matchingPatterns = included.where(
        (pattern) =>
            matchesPattern(name, pattern) ||
            (mappedName != null && matchesPattern(mappedName, pattern)),
      );
      if (matchingPatterns.isEmpty) {
        continue;
      }
      matchedPatterns.addAll(matchingPatterns);
      if (_isExcludedModel(name, mappedName: mappedName)) {
        continue;
      }
      _resolveRefType(
        '#/components/schemas/$name',
        usage: UsageKind.shared,
        suggestedName: name,
      );
    }
    for (final pattern in included) {
      if (!matchedPatterns.contains(pattern)) {
        _diagnostics.warning(
          'filter.model_pattern_unmatched',
          'The included_models filter `$pattern` did not match any component '
              'schema.',
          source: _diagnosticSource,
          location: r'$.output.included_models',
        );
      }
    }
  }

  void _includeAllModels() {
    final sortedNames = _schemas.keys.toList(growable: false)..sort();
    for (final name in sortedNames) {
      final mappedName = config.generation.mappings.models[name];
      if (_isExcludedModel(name, mappedName: mappedName)) {
        continue;
      }
      _resolveRefType(
        '#/components/schemas/$name',
        usage: UsageKind.shared,
        suggestedName: name,
      );
    }
  }

  bool _isExcludedModel(String refName, {String? mappedName}) {
    final patterns = config.output.excludedModels;
    return matchesAnyPattern(refName, patterns) ||
        (mappedName != null && matchesAnyPattern(mappedName, patterns));
  }

  String _buildMethodName(String? operationId, String method, String path) {
    if (operationId != null && operationId.trim().isNotEmpty) {
      final rawWords = splitWords(operationId);
      final trimmedWords = <String>[];
      for (var index = 0; index < rawWords.length; index++) {
        final word = rawWords[index];
        if (word.toLowerCase() == 'api' &&
            index + 1 < rawWords.length &&
            RegExp(r'^v\d+$').hasMatch(rawWords[index + 1].toLowerCase())) {
          break;
        }
        trimmedWords.add(word);
      }

      if (trimmedWords.isNotEmpty) {
        return toCamelCase(trimmedWords.join(' '));
      }
    }

    final words = <String>[method.toLowerCase()];
    for (final segment in path.split('/')) {
      if (segment.isEmpty ||
          segment == 'api' ||
          RegExp(r'^v\d+$').hasMatch(segment)) {
        continue;
      }
      if (segment.startsWith('{') && segment.endsWith('}')) {
        words.add('by');
        words.add(segment.substring(1, segment.length - 1));
      } else {
        words.add(segment);
      }
    }
    return toCamelCase(words.join(' '));
  }

  String _mappedOperationMethodName(
    List<String> mappingKeys, {
    required String fallback,
  }) {
    String? requested;
    for (final key in mappingKeys) {
      requested = config.generation.mappings.operations[key];
      if (requested != null) {
        break;
      }
    }
    if (requested == null) {
      return fallback;
    }
    return _mappedIdentifier(
      requested,
      fallback: fallback,
      mappingKind: 'operation',
      mappingSource: mappingKeys.first,
      diagnosticLocation: r'$.generation.mappings.operations',
    );
  }

  String? _mappedNestedName(
    Map<String, Map<String, String>> mappings,
    List<String> contexts,
    String wireName,
  ) {
    for (final context in contexts) {
      final mapped = mappings[context]?[wireName];
      if (mapped != null) {
        return mapped;
      }
    }
    return mappings['*']?[wireName];
  }

  String _mappedIdentifier(
    String requested, {
    required String fallback,
    required String mappingKind,
    required String mappingSource,
    required String diagnosticLocation,
  }) {
    final sanitized = sanitizeIdentifier(requested.trim(), fallback: fallback);
    if (sanitized != requested.trim()) {
      _diagnostics.warning(
        'config.${mappingKind}_mapping_sanitized',
        '$mappingKind mapping `$mappingSource -> $requested` is not a valid '
            'Dart identifier and was changed to `$sanitized`.',
        source: config.configPath,
        location: diagnosticLocation,
      );
    }
    return sanitized;
  }

  String _mappedBodyFieldName(String operationContext, String wireName) {
    final mapped = _mappedNestedName(
      config.generation.mappings.properties,
      <String>[operationContext, '${operationContext}RequestBody'],
      wireName,
    );
    return _mappedIdentifier(
      mapped ?? toCamelCase(wireName),
      fallback: 'value',
      mappingKind: 'property',
      mappingSource: '$operationContext.$wireName',
      diagnosticLocation: '#/paths/$operationContext/requestBody',
    );
  }

  String _uniqueOperationArgumentName(
    String requested,
    Set<String> usedNames, {
    required String operationContext,
    required String wireName,
  }) {
    var candidate = requested;
    var suffix = 1;
    while (!usedNames.add(candidate)) {
      suffix += 1;
      candidate = '$requested$suffix';
    }
    if (candidate != requested) {
      _diagnostics.warning(
        'openapi.operation_argument_name_collision',
        'Parameter `$wireName` in operation `$operationContext` maps to the '
            'reserved name `$requested` and was changed to `$candidate`.',
        source: _diagnosticSource,
        location: '#/paths/$operationContext',
      );
    }
    return candidate;
  }

  String _extractVersion(String path) {
    final match = RegExp(r'/api/(v\d+)(?:/|$)').firstMatch(path);
    return match?.group(1) ?? 'v1';
  }

  String? _extractVersionFromSources(List<String> sources) {
    if (sources.length != 1) {
      _diagnostics.warning(
        'config.source_version_requires_single_source',
        'extract_version_from_url cannot reliably determine an operation '
            'source after merging multiple documents; falling back to the '
            'API path.',
        source: _diagnosticSource,
        location: r'$.output.extract_version_from_url',
      );
      return null;
    }

    final source = sources.single;
    final uri = isHttpUrl(source) || source.startsWith('file://')
        ? Uri.parse(source)
        : Uri.file(source);
    for (final value in uri.queryParameters.values) {
      final match = RegExp(
        r'^v(\d+)$',
        caseSensitive: false,
      ).firstMatch(value.trim());
      if (match != null) {
        return 'v${match.group(1)}';
      }
    }
    for (final segment in uri.pathSegments.reversed) {
      final match = RegExp(
        r'(?:^|[^a-z0-9])v(\d+)(?:[^0-9]|$)',
        caseSensitive: false,
      ).firstMatch(segment);
      if (match != null) {
        return 'v${match.group(1)}';
      }
    }

    _diagnostics.warning(
      'config.source_version_not_found',
      'Unable to extract a version from `$source`; falling back to the API '
          'path.',
      source: source,
      location: r'$.output.extract_version_from_url',
    );
    return null;
  }

  List<Map<String, dynamic>> _resolveParameters(dynamic rawParameters) {
    if (rawParameters is! List) {
      return const <Map<String, dynamic>>[];
    }
    return rawParameters
        .map((parameter) => _resolveParameterRef(_asMap(parameter)))
        .where((parameter) => parameter.isNotEmpty)
        .toList(growable: false);
  }

  List<Map<String, dynamic>> _mergeParameters(
    List<Map<String, dynamic>> pathLevel,
    List<Map<String, dynamic>> operationLevel,
  ) {
    final merged = <String, Map<String, dynamic>>{};
    for (final parameter in pathLevel) {
      merged[_parameterKey(parameter)] = parameter;
    }
    for (final parameter in operationLevel) {
      merged[_parameterKey(parameter)] = parameter;
    }
    return merged.values.toList(growable: false);
  }

  String _parameterKey(Map<String, dynamic> parameter) {
    return '${parameter['in']}:${parameter['name']}';
  }

  Map<String, dynamic> _resolveParameterRef(Map<String, dynamic> parameter) {
    final ref = parameter[r'$ref'] as String?;
    if (ref == null) {
      return parameter;
    }
    final refName = _refName(ref);
    final resolved = _asMap(_parameters[refName]);
    if (resolved.isEmpty) {
      _reportUnresolvedRef(ref, componentKind: 'parameter');
      return parameter;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(parameter)..remove(r'$ref'),
    );
  }

  ApiParameter _parseParameter(
    Map<String, dynamic> rawParameter, {
    required String operationContext,
    required List<String> mappingKeys,
  }) {
    final wireName = rawParameter['name']?.toString() ?? 'value';
    final location = rawParameter['in']?.toString() ?? 'query';
    final parameterLocation =
        '#/paths/$operationContext/parameters/$location/$wireName';
    if (!const <String>{
      'path',
      'query',
      'header',
      'cookie',
    }.contains(location)) {
      _diagnostics.error(
        'openapi.unsupported_parameter_location',
        'Parameter `$wireName` uses unsupported in value `$location`.',
        source: _diagnosticSource,
        location: parameterLocation,
      );
    }
    final required = location == 'path'
        ? true
        : rawParameter['required'] as bool? ?? false;
    if (location == 'path' && rawParameter['required'] != true) {
      _diagnostics.warning(
        'openapi.path_parameter_forced_required',
        'Path parameter `$wireName` must be required according to OpenAPI and '
            'was treated as required.',
        source: _diagnosticSource,
        location: parameterLocation,
      );
    }
    final schema = _extractSchema(rawParameter);
    final defaultValue = schema['default'];
    final resolvedType = _resolveType(
      schema,
      usage: UsageKind.request,
      suggestedName: '$operationContext${toPascalCase(wireName)}Parameter',
    );
    final style = _parameterStyle(
      rawParameter['style'],
      location: location,
      wireName: wireName,
      diagnosticLocation: parameterLocation,
    );
    final explode =
        rawParameter['explode'] as bool? ?? style == ApiParameterStyle.form;
    _validateParameterSerialization(
      schema: schema,
      location: location,
      wireName: wireName,
      style: style,
      explode: explode,
      diagnosticLocation: parameterLocation,
    );
    final allowReserved = rawParameter['allowReserved'] as bool? ?? false;
    if (allowReserved && location != 'query') {
      _diagnostics.warning(
        'openapi.allow_reserved_ignored',
        'Parameter `$wireName` uses allowReserved outside query parameters; '
            'the declaration will be ignored.',
        source: _diagnosticSource,
        location: parameterLocation,
      );
    }
    final parameterContent = _selectParameterContent(
      rawParameter['content'] as Map?,
      wireName: wireName,
      diagnosticLocation: parameterLocation,
    );

    final mappedName = _mappedNestedName(
      config.generation.mappings.parameters,
      mappingKeys,
      wireName,
    );
    final parameterName = _mappedIdentifier(
      mappedName ?? toCamelCase(wireName),
      fallback: 'value',
      mappingKind: 'parameter',
      mappingSource: wireName,
      diagnosticLocation: parameterLocation,
    );

    return ApiParameter(
      name: parameterName,
      wireName: wireName,
      location: location,
      type: !required && defaultValue == null
          ? resolvedType.asNullable()
          : resolvedType,
      required: required,
      style: style,
      explode: explode,
      allowReserved: allowReserved && location == 'query',
      contentType: parameterContent?.key,
      description: rawParameter['description'] as String?,
      defaultValue: defaultValue,
    );
  }

  ApiParameterStyle _parameterStyle(
    dynamic rawStyle, {
    required String location,
    required String wireName,
    required String diagnosticLocation,
  }) {
    final defaultStyle = switch (location) {
      'query' || 'cookie' => ApiParameterStyle.form,
      _ => ApiParameterStyle.simple,
    };
    if (rawStyle == null) {
      return defaultStyle;
    }

    final style = switch (rawStyle.toString()) {
      'matrix' => ApiParameterStyle.matrix,
      'label' => ApiParameterStyle.label,
      'form' => ApiParameterStyle.form,
      'simple' => ApiParameterStyle.simple,
      'spaceDelimited' => ApiParameterStyle.spaceDelimited,
      'pipeDelimited' => ApiParameterStyle.pipeDelimited,
      'deepObject' => ApiParameterStyle.deepObject,
      _ => null,
    };
    if (style == null) {
      _diagnostics.error(
        'openapi.unsupported_parameter_style',
        'Parameter `$wireName` uses unknown style `$rawStyle`.',
        source: _diagnosticSource,
        location: diagnosticLocation,
      );
      return defaultStyle;
    }
    return style;
  }

  void _validateParameterSerialization({
    required Map<String, dynamic> schema,
    required String location,
    required String wireName,
    required ApiParameterStyle style,
    required bool explode,
    required String diagnosticLocation,
  }) {
    final allowedStyles = switch (location) {
      'path' => const <ApiParameterStyle>{
        ApiParameterStyle.matrix,
        ApiParameterStyle.label,
        ApiParameterStyle.simple,
      },
      'query' => const <ApiParameterStyle>{
        ApiParameterStyle.form,
        ApiParameterStyle.spaceDelimited,
        ApiParameterStyle.pipeDelimited,
        ApiParameterStyle.deepObject,
      },
      'header' => const <ApiParameterStyle>{ApiParameterStyle.simple},
      'cookie' => const <ApiParameterStyle>{ApiParameterStyle.form},
      _ => const <ApiParameterStyle>{},
    };
    if (!allowedStyles.contains(style)) {
      _diagnostics.error(
        'openapi.invalid_parameter_style',
        'Parameter `$wireName` with in=$location does not allow '
            'style=${style.name}.',
        source: _diagnosticSource,
        location: diagnosticLocation,
      );
    }

    final materialized = _materializeSchema(schema);
    final schemaType = _extractTypeValue(materialized);
    if (style == ApiParameterStyle.deepObject && schemaType != 'object') {
      _diagnostics.error(
        'openapi.deep_object_requires_object',
        'Parameter `$wireName` uses deepObject, but its schema is not an '
            'object.',
        source: _diagnosticSource,
        location: diagnosticLocation,
      );
    }
    if ((style == ApiParameterStyle.spaceDelimited ||
            style == ApiParameterStyle.pipeDelimited) &&
        schemaType != 'array') {
      _diagnostics.error(
        'openapi.delimited_parameter_requires_array',
        'Parameter `$wireName` uses ${style.name}, but its schema is not an '
            'array.',
        source: _diagnosticSource,
        location: diagnosticLocation,
      );
    }
    if (style == ApiParameterStyle.deepObject && !explode) {
      _diagnostics.warning(
        'openapi.deep_object_explode_false',
        'deepObject parameter `$wireName` has explode=false, which has no '
            'standardized wire representation; treating it as explode=true.',
        source: _diagnosticSource,
        location: diagnosticLocation,
      );
    }
  }

  MapEntry<String, Map<String, dynamic>>? _selectParameterContent(
    Map? rawContent, {
    required String wireName,
    required String diagnosticLocation,
  }) {
    if (rawContent == null) {
      return null;
    }
    final content = rawContent.cast<String, dynamic>();
    if (content.length != 1) {
      _diagnostics.error(
        'openapi.parameter_content_count',
        'The content of parameter `$wireName` must contain exactly one media '
            'type.',
        source: _diagnosticSource,
        location: '$diagnosticLocation/content',
      );
    }
    if (content.isEmpty) {
      return null;
    }
    final first = content.entries.first;
    return MapEntry(first.key, _asMap(first.value));
  }

  ApiRequestBody? _parseRequestBody(
    dynamic rawRequestBody, {
    required String operationContext,
    required Set<String> usedArgumentNames,
  }) {
    final requestBody = _resolveRequestBodyRef(_asMap(rawRequestBody));
    if (requestBody.isEmpty) {
      return null;
    }

    final content = _selectRequestContent(requestBody['content'] as Map?);
    if (content == null) {
      return null;
    }

    if (_isMultipartContentType(content.key)) {
      return _parseMultipartRequestBody(
        content: content,
        requestBody: requestBody,
        operationContext: operationContext,
        usedArgumentNames: usedArgumentNames,
      );
    }
    if (_isFormUrlEncodedContentType(content.key)) {
      return _parseFormRequestBody(
        content: content,
        requestBody: requestBody,
        operationContext: operationContext,
        usedArgumentNames: usedArgumentNames,
      );
    }

    final schema = _asMap(content.value['schema']);
    if (schema.isEmpty) {
      _diagnostics.error(
        'openapi.request_body_schema_missing',
        'Request body content `${content.key}` does not define a schema.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/requestBody/content/${content.key}',
      );
      return null;
    }
    final required = requestBody['required'] as bool? ?? false;
    if (_isBinaryContentType(content.key) || _isBinarySchema(schema)) {
      final binaryType = const DartType.named('Uint8List');
      return ApiRequestBody(
        kind: ApiRequestBodyKind.binary,
        type: required ? binaryType : binaryType.asNullable(),
        required: required,
        parameterName: 'body',
        contentType: content.key,
      );
    }

    final normalizedMediaType = _normalizedContentType(content.key);
    if (!_isJsonContentType(normalizedMediaType) &&
        !normalizedMediaType.startsWith('text/')) {
      _diagnostics.error(
        'openapi.unsupported_request_content_type',
        'Request body media type `${content.key}` has no reliable Dart '
            'serializer. Supported media types are JSON/+json, text/*, '
            'multipart, form-urlencoded, and binary.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/requestBody/content/${content.key}',
      );
      return null;
    }

    final bodyType = _resolveType(
      schema,
      usage: UsageKind.request,
      suggestedName: '${operationContext}RequestBody',
    );
    return ApiRequestBody(
      kind: ApiRequestBodyKind.json,
      type: required ? bodyType : bodyType.asNullable(),
      required: required,
      parameterName: 'body',
      contentType: content.key,
    );
  }

  ApiRequestBody? _parseMultipartRequestBody({
    required MapEntry<String, Map<String, dynamic>> content,
    required Map<String, dynamic> requestBody,
    required String operationContext,
    required Set<String> usedArgumentNames,
  }) {
    final rawSchema = _asMap(content.value['schema']);
    if (rawSchema.isEmpty) {
      return null;
    }

    final schema =
        _mergeComposedSchema(rawSchema) ?? _materializeSchema(rawSchema);
    final bodyRequired = requestBody['required'] as bool? ?? false;
    final multipartFields = _parseMultipartFields(
      schema,
      operationContext: operationContext,
      usedArgumentNames: usedArgumentNames,
      bodyRequired: bodyRequired,
    );
    if (multipartFields.isEmpty) {
      return null;
    }

    return ApiRequestBody(
      kind: ApiRequestBodyKind.multipart,
      required: bodyRequired,
      parameterName: 'parts',
      contentType: content.key,
      multipartFields: multipartFields,
    );
  }

  ApiRequestBody? _parseFormRequestBody({
    required MapEntry<String, Map<String, dynamic>> content,
    required Map<String, dynamic> requestBody,
    required String operationContext,
    required Set<String> usedArgumentNames,
  }) {
    final rawSchema = _asMap(content.value['schema']);
    if (rawSchema.isEmpty) {
      _diagnostics.error(
        'openapi.form_schema_missing',
        'The application/x-www-form-urlencoded request body does not define '
            'a schema.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/requestBody/content/${content.key}',
      );
      return null;
    }

    final schema =
        _mergeComposedSchema(rawSchema) ?? _materializeSchema(rawSchema);
    final bodyRequired = requestBody['required'] as bool? ?? false;
    final formFields = _parseFormFields(
      schema,
      operationContext: operationContext,
      encoding: _asMap(content.value['encoding']),
      usedArgumentNames: usedArgumentNames,
      bodyRequired: bodyRequired,
    );
    if (formFields.isEmpty) {
      _diagnostics.error(
        'openapi.form_object_required',
        'application/x-www-form-urlencoded currently requires an object body '
            'schema with properties.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/requestBody/content/${content.key}',
      );
      return null;
    }

    return ApiRequestBody(
      kind: ApiRequestBodyKind.formUrlEncoded,
      required: bodyRequired,
      parameterName: 'fields',
      contentType: content.key,
      formFields: formFields,
    );
  }

  List<ApiMultipartField> _parseFormFields(
    Map<String, dynamic> schema, {
    required String operationContext,
    required Map<String, dynamic> encoding,
    required Set<String> usedArgumentNames,
    required bool bodyRequired,
  }) {
    final properties =
        (schema['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final requiredFields = _stringSet(schema['required']);
    final fields = <ApiMultipartField>[];

    for (final entry in properties.entries) {
      final wireName = entry.key;
      final propertySchema = _asMap(entry.value);
      final fieldEncoding = _asMap(encoding[wireName]);
      final style = fieldEncoding['style']?.toString() ?? 'form';
      final explode = fieldEncoding['explode'] as bool? ?? true;
      if (style != 'form' || !explode) {
        _diagnostics.warning(
          'openapi.form_field_encoding_requires_adapter',
          'Form field `$wireName` uses style=$style, explode=$explode. The '
              'generator will preserve its field type and let the API '
              'transport adapter serialize it.',
          source: _diagnosticSource,
          location:
              '#/paths/$operationContext/requestBody/content/application~1x-www-form-urlencoded/encoding/$wireName',
        );
      }
      final type = _resolveType(
        propertySchema,
        usage: UsageKind.request,
        suggestedName: '$operationContext${toPascalCase(wireName)}Field',
      );
      final isRequired = bodyRequired && requiredFields.contains(wireName);
      final fieldName = _uniqueOperationArgumentName(
        _mappedBodyFieldName(operationContext, wireName),
        usedArgumentNames,
        operationContext: operationContext,
        wireName: wireName,
      );
      fields.add(
        ApiMultipartField(
          name: fieldName,
          wireName: wireName,
          type: isRequired ? type : type.asNullable(),
          required: isRequired,
          description: _descriptionFor(propertySchema),
          contentType: fieldEncoding['contentType']?.toString(),
        ),
      );
    }

    return fields;
  }

  List<ApiMultipartField> _parseMultipartFields(
    Map<String, dynamic> schema, {
    required String operationContext,
    required Set<String> usedArgumentNames,
    required bool bodyRequired,
  }) {
    final properties =
        (schema['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final requiredFields = _stringSet(schema['required']);
    final fields = <ApiMultipartField>[];

    for (final entry in properties.entries) {
      final wireName = entry.key;
      final propertySchema = _asMap(entry.value);
      final type = _resolveMultipartFieldType(
        propertySchema,
        usage: UsageKind.request,
        suggestedName: '$operationContext${toPascalCase(wireName)}Part',
      );
      final isRequired = bodyRequired && requiredFields.contains(wireName);
      final nullableType = isRequired ? type : type.asNullable();
      final fieldName = _uniqueOperationArgumentName(
        _mappedBodyFieldName(operationContext, wireName),
        usedArgumentNames,
        operationContext: operationContext,
        wireName: wireName,
      );

      fields.add(
        ApiMultipartField(
          name: fieldName,
          wireName: wireName,
          type: nullableType,
          required: isRequired,
          description: _descriptionFor(propertySchema),
          contentType: _multipartContentTypeForField(nullableType),
        ),
      );
    }

    return fields;
  }

  DartType _resolveMultipartFieldType(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    if (schema.isEmpty) {
      return const DartType.dynamicType();
    }

    final nullableBranch = _extractNullableBranch(schema);
    if (nullableBranch != null) {
      return _resolveMultipartFieldType(
        nullableBranch,
        usage: usage,
        suggestedName: suggestedName,
      ).asNullable();
    }

    final materialized =
        _mergeComposedSchema(_materializeSchema(schema)) ??
        _materializeSchema(schema);
    if (_isBinarySchema(materialized)) {
      return _multipartBinaryType();
    }

    if (_extractTypeValue(materialized) == 'array') {
      final itemSchema = _materializeSchema(_asMap(materialized['items']));
      if (_isBinarySchema(itemSchema)) {
        return DartType.list(_multipartBinaryType());
      }
    }

    final ref = schema[r'$ref'] as String?;
    if (ref != null) {
      return _resolveRefType(ref, usage: usage, suggestedName: suggestedName);
    }

    return _resolveType(schema, usage: usage, suggestedName: suggestedName);
  }

  DartType _multipartBinaryType() {
    switch (config.generation.preset.multipartBinaryStyle) {
      case BinaryTransportStyle.multipartFile:
        return const DartType.named('MultipartFile');
      case BinaryTransportStyle.file:
        return const DartType.named('File');
      case BinaryTransportStyle.bytes:
        return const DartType.named('Uint8List');
      case BinaryTransportStyle.string:
        return const DartType.named('String');
    }
  }

  String? _multipartContentTypeForField(DartType type) {
    return _isStructuredMultipartType(type) ? 'application/json' : null;
  }

  bool _isStructuredMultipartType(DartType type) {
    switch (type.kind) {
      case TypeKind.map:
        return true;
      case TypeKind.list:
        final itemType = type.arguments.first;
        if (_isPrimitiveMultipartNamedType(itemType)) {
          return false;
        }
        return true;
      case TypeKind.objectType:
        return true;
      case TypeKind.named:
        final model = _models[type.name];
        return model != null && model.kind != ModelKind.enumType;
      case TypeKind.dynamicType:
      case TypeKind.voidType:
        return false;
    }
  }

  bool _isPrimitiveMultipartNamedType(DartType type) {
    if (type.kind != TypeKind.named) {
      return false;
    }
    const primitiveNames = <String>{
      'String',
      'int',
      'num',
      'double',
      'bool',
      'DateTime',
      'MultipartFile',
      'File',
      'Uint8List',
    };
    final model = _models[type.name];
    if (model != null && model.kind == ModelKind.enumType) {
      return true;
    }
    return primitiveNames.contains(type.name);
  }

  bool _isMultipartContentType(String contentType) {
    return _normalizedContentType(contentType) == 'multipart/form-data';
  }

  bool _isFormUrlEncodedContentType(String contentType) {
    return _normalizedContentType(contentType) ==
        'application/x-www-form-urlencoded';
  }

  bool _isBinaryContentType(String contentType) {
    return _normalizedContentType(contentType) == 'application/octet-stream';
  }

  String _normalizedContentType(String contentType) {
    return contentType.split(';').first.trim().toLowerCase();
  }

  Map<String, dynamic> _resolveRequestBodyRef(
    Map<String, dynamic> requestBody,
  ) {
    final ref = requestBody[r'$ref'] as String?;
    if (ref == null) {
      return requestBody;
    }
    final refName = _refName(ref);
    final resolved = _asMap(_requestBodies[refName]);
    if (resolved.isEmpty) {
      _reportUnresolvedRef(ref, componentKind: 'requestBody');
      return requestBody;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(requestBody)..remove(r'$ref'),
    );
  }

  ({
    List<ApiResponse> responses,
    DartType returnType,
    String? primaryStatusCode,
  })
  _parseResponses(dynamic rawResponses, {required String operationContext}) {
    final rawResponseMap =
        (rawResponses as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    if (rawResponseMap.isEmpty) {
      _diagnostics.error(
        'openapi.responses_missing',
        'Operation `$operationContext` does not define responses.',
        source: _diagnosticSource,
        location: '#/paths/$operationContext/responses',
      );
      return (
        responses: const <ApiResponse>[],
        returnType: _wrapReturnType(const DartType.voidType()),
        primaryStatusCode: null,
      );
    }

    final entries = rawResponseMap.entries.toList()
      ..sort((left, right) => _compareResponseCodes(left.key, right.key));
    final responses = <ApiResponse>[];
    for (final entry in entries) {
      final statusCode = entry.key;
      final isSuccess = _isSuccessCode(statusCode);
      final response = _resolveResponseRef(_asMap(entry.value));
      final content = _selectContent(response['content'] as Map?);
      final parsedBody = _parseResponseBody(
        content,
        isSuccess: isSuccess,
        operationContext: operationContext,
        statusCode: statusCode,
      );
      responses.add(
        ApiResponse(
          statusCode: statusCode,
          isSuccess: isSuccess,
          isDefault: statusCode == 'default',
          bodyKind: parsedBody.kind,
          bodyType: parsedBody.type,
          contentType: content?.key,
          description: response['description']?.toString(),
          headers: _parseResponseHeaders(
            response['headers'],
            operationContext: operationContext,
            statusCode: statusCode,
          ),
        ),
      );
    }

    final successResponses = responses
        .where((response) => response.isSuccess)
        .toList(growable: false);
    if (successResponses.isEmpty) {
      _diagnostics.warning(
        'openapi.success_response_missing',
        'Operation `$operationContext` has no explicit 2xx response. '
            '`default` is treated as an error response, so the method will '
            'return void.',
        source: _diagnosticSource,
        location: '#/paths/$operationContext/responses',
      );
      return (
        responses: responses,
        returnType: _wrapReturnType(const DartType.voidType()),
        primaryStatusCode: null,
      );
    }

    final bodyResponses = successResponses
        .where((response) => response.hasBody)
        .toList(growable: false);
    if (bodyResponses.isEmpty) {
      final primary = _preferredSuccessResponse(successResponses);
      return (
        responses: responses,
        returnType: _wrapReturnType(const DartType.voidType()),
        primaryStatusCode: primary.statusCode,
      );
    }

    final responseFamilies = bodyResponses.map(_responseBodyFamily).toSet();
    if (responseFamilies.length > 1 &&
        (responseFamilies.contains('binary') ||
            responseFamilies.contains('stream'))) {
      _diagnostics.error(
        'openapi.mixed_success_media_types',
        'Successful responses for operation `$operationContext` mix '
            'binary/stream and other media types, which a single Retrofit '
            'method cannot decode safely.',
        source: _diagnosticSource,
        location: '#/paths/$operationContext/responses',
      );
    }

    final primary = _preferredSuccessResponse(bodyResponses);
    final renderedTypes = bodyResponses
        .map((response) => response.bodyType.render())
        .toSet();
    var resultType = primary.bodyType;
    if (renderedTypes.length > 1) {
      _diagnostics.warning(
        'openapi.multiple_success_response_types',
        'Successful responses for operation `$operationContext` have '
            'different body types: ${renderedTypes.toList()..sort()}. The '
            'return type falls back to Object?, while complete '
            'status/content/header metadata remains available in the IR.',
        source: _diagnosticSource,
        location: '#/paths/$operationContext/responses',
      );
      resultType = const DartType.objectType(nullable: true);
    }

    return (
      responses: responses,
      returnType: _wrapReturnType(
        resultType,
        wrapExternal:
            primary.bodyKind == ApiResponseBodyKind.json ||
            primary.bodyKind == ApiResponseBodyKind.other,
      ),
      primaryStatusCode: primary.statusCode,
    );
  }

  ({ApiResponseBodyKind kind, DartType type}) _parseResponseBody(
    MapEntry<String, Map<String, dynamic>>? content, {
    required bool isSuccess,
    required String operationContext,
    required String statusCode,
  }) {
    if (content == null) {
      return (kind: ApiResponseBodyKind.none, type: const DartType.voidType());
    }
    final mediaType = _normalizedContentType(content.key);
    final schema = _asMap(content.value['schema']);
    if (_isBinaryContentType(mediaType) ||
        (schema.isNotEmpty && _isBinarySchema(schema))) {
      return switch (config.generation.api.binaryResponseMode) {
        BinaryResponseMode.bytes => (
          kind: ApiResponseBodyKind.bytes,
          type: const DartType.named('Uint8List'),
        ),
        BinaryResponseMode.stream => (
          kind: ApiResponseBodyKind.stream,
          type: const DartType.named('ResponseBody'),
        ),
      };
    }
    if (mediaType.startsWith('text/')) {
      return (
        kind: ApiResponseBodyKind.text,
        type: const DartType.named('String'),
      );
    }
    if (!_isJsonContentType(mediaType) && mediaType != '*/*') {
      _diagnostics.error(
        'openapi.unsupported_response_content_type',
        'Response `$statusCode` media type `${content.key}` has no reliable '
            'Dart decoder. Supported media types are JSON/+json, text/*, and '
            'binary.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/responses/$statusCode/content/${content.key}',
      );
      return (
        kind: ApiResponseBodyKind.other,
        type: const DartType.objectType(nullable: true),
      );
    }
    if (schema.isEmpty) {
      _diagnostics.warning(
        'openapi.response_schema_missing',
        'Response `$statusCode` content `${content.key}` does not define a '
            'schema; the return type falls back to Object?.',
        source: _diagnosticSource,
        location:
            '#/paths/$operationContext/responses/$statusCode/content/${content.key}',
      );
      return (
        kind: ApiResponseBodyKind.other,
        type: const DartType.objectType(nullable: true),
      );
    }

    final usage = isSuccess ? UsageKind.result : UsageKind.shared;
    final suggestedName = isSuccess
        ? '$operationContext${statusCode}Response'
        : '$operationContext${statusCode}Error';
    if (isSuccess &&
        config.generation.api.responseWrapper.detectStandardEnvelope &&
        config.generation.api.responseWrapper.mode ==
            ResponseWrapperMode.externalGeneric) {
      final dataSchema = _extractEnvelopeDataSchema(schema);
      if (dataSchema != null) {
        return (
          kind: ApiResponseBodyKind.json,
          type: _resolveType(
            dataSchema,
            usage: usage,
            suggestedName: '$operationContext${statusCode}Data',
          ),
        );
      }
    }

    return (
      kind: _isJsonContentType(mediaType)
          ? ApiResponseBodyKind.json
          : ApiResponseBodyKind.other,
      type: _resolveType(schema, usage: usage, suggestedName: suggestedName),
    );
  }

  List<ApiResponseHeader> _parseResponseHeaders(
    dynamic rawHeaders, {
    required String operationContext,
    required String statusCode,
  }) {
    final headers =
        (rawHeaders as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final result = <ApiResponseHeader>[];
    final entries = headers.entries.toList()
      ..sort((left, right) => left.key.compareTo(right.key));
    for (final entry in entries) {
      final header = _resolveHeaderRef(_asMap(entry.value));
      final schema = _extractSchema(header);
      final required = header['required'] as bool? ?? false;
      final type = _resolveType(
        schema,
        usage: UsageKind.shared,
        suggestedName:
            '$operationContext$statusCode${toPascalCase(entry.key)}Header',
      );
      result.add(
        ApiResponseHeader(
          name: entry.key,
          type: required ? type : type.asNullable(),
          required: required,
          description: header['description']?.toString(),
        ),
      );
    }
    return result;
  }

  ApiResponse _preferredSuccessResponse(List<ApiResponse> responses) {
    const preferredCodes = <String>['200', '201', '202', '203', '206', '204'];
    for (final code in preferredCodes) {
      for (final response in responses) {
        if (response.statusCode == code) {
          return response;
        }
      }
    }
    return responses.first;
  }

  String _responseBodyFamily(ApiResponse response) {
    return switch (response.bodyKind) {
      ApiResponseBodyKind.bytes => 'binary',
      ApiResponseBodyKind.stream => 'stream',
      ApiResponseBodyKind.text => 'text',
      ApiResponseBodyKind.json => 'json',
      ApiResponseBodyKind.other => 'other',
      ApiResponseBodyKind.none => 'none',
    };
  }

  int _compareResponseCodes(String left, String right) {
    int priority(String code) {
      if (RegExp(r'^\d{3}$').hasMatch(code)) {
        return int.parse(code);
      }
      if (code.toUpperCase() == '2XX') {
        return 299;
      }
      if (code == 'default') {
        return 1000;
      }
      return 900;
    }

    final priorityCompare = priority(left).compareTo(priority(right));
    return priorityCompare != 0 ? priorityCompare : left.compareTo(right);
  }

  bool _isSuccessCode(String code) {
    return RegExp(r'^2\d\d$').hasMatch(code) || code.toUpperCase() == '2XX';
  }

  Map<String, dynamic> _resolveResponseRef(Map<String, dynamic> response) {
    final ref = response[r'$ref'] as String?;
    if (ref == null) {
      return response;
    }
    final refName = _refName(ref);
    final resolved = _asMap(_responses[refName]);
    if (resolved.isEmpty) {
      _reportUnresolvedRef(ref, componentKind: 'response');
      return response;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(response)..remove(r'$ref'),
    );
  }

  Map<String, dynamic> _resolveHeaderRef(Map<String, dynamic> header) {
    final ref = header[r'$ref'] as String?;
    if (ref == null) {
      return header;
    }
    final refName = _refName(ref);
    final resolved = _asMap(_headers[refName]);
    if (resolved.isEmpty) {
      _reportUnresolvedRef(ref, componentKind: 'header');
      return header;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(header)..remove(r'$ref'),
    );
  }

  MapEntry<String, Map<String, dynamic>>? _selectContent(Map? rawContent) {
    final content =
        rawContent?.cast<String, dynamic>() ?? const <String, dynamic>{};
    if (content.isEmpty) {
      return null;
    }

    const preferredTypes = <String>[
      'application/json',
      'application/problem+json',
    ];
    for (final preferredType in preferredTypes) {
      if (content.containsKey(preferredType)) {
        return MapEntry(preferredType, _asMap(content[preferredType]));
      }
    }

    final jsonTypes =
        content.keys
            .where((mediaType) => _isJsonContentType(mediaType))
            .toList(growable: false)
          ..sort();
    if (jsonTypes.isNotEmpty) {
      final mediaType = jsonTypes.first;
      return MapEntry(mediaType, _asMap(content[mediaType]));
    }

    final firstKey = content.keys.toList(growable: false)..sort();
    final mediaType = firstKey.first;
    return MapEntry(mediaType, _asMap(content[mediaType]));
  }

  MapEntry<String, Map<String, dynamic>>? _selectRequestContent(
    Map? rawContent,
  ) {
    final content =
        rawContent?.cast<String, dynamic>() ?? const <String, dynamic>{};
    if (content.isEmpty) {
      return null;
    }

    const preferredTypes = <String>[
      'multipart/form-data',
      'application/json',
      'application/x-www-form-urlencoded',
      'application/octet-stream',
    ];
    for (final preferredType in preferredTypes) {
      if (content.containsKey(preferredType)) {
        return MapEntry(preferredType, _asMap(content[preferredType]));
      }
    }

    final jsonTypes =
        content.keys
            .where((mediaType) => _isJsonContentType(mediaType))
            .toList(growable: false)
          ..sort();
    if (jsonTypes.isNotEmpty) {
      final mediaType = jsonTypes.first;
      return MapEntry(mediaType, _asMap(content[mediaType]));
    }

    final firstKey = content.keys.toList(growable: false)..sort();
    final mediaType = firstKey.first;
    return MapEntry(mediaType, _asMap(content[mediaType]));
  }

  bool _isJsonContentType(String contentType) {
    final normalized = _normalizedContentType(contentType);
    return normalized == 'application/json' || normalized.endsWith('+json');
  }

  Map<String, dynamic> _extractSchema(Map<String, dynamic> container) {
    final direct = _asMap(container['schema']);
    if (direct.isNotEmpty) {
      return direct;
    }
    final content = _selectContent(container['content'] as Map?);
    if (content == null) {
      return const <String, dynamic>{};
    }
    return _asMap(content.value['schema']);
  }

  DartType _wrapReturnType(DartType innerType, {bool wrapExternal = true}) {
    var result = innerType;
    if (wrapExternal &&
        config.generation.api.responseWrapper.mode ==
            ResponseWrapperMode.externalGeneric) {
      final wrapperClass =
          config.generation.api.responseWrapper.externalClassName ??
          'BaseResult';
      result = DartType.named(wrapperClass, arguments: <DartType>[result]);
    }
    if (config.generation.api.responseMetadataMode ==
        ResponseMetadataMode.httpResponse) {
      result = DartType.named('HttpResponse', arguments: <DartType>[result]);
    }
    return result;
  }

  Map<String, dynamic>? _extractEnvelopeDataSchema(
    Map<String, dynamic> schema,
  ) {
    final materialized = _materializeSchema(schema);
    if (!_isStandardEnvelope(materialized)) {
      return null;
    }

    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final dataField = config.generation.api.responseWrapper.successDataField;
    return _asMap(properties[dataField]);
  }

  bool _isStandardEnvelope(Map<String, dynamic> schema) {
    final properties =
        (schema['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final dataField = config.generation.api.responseWrapper.successDataField;
    if (!properties.containsKey(dataField)) {
      return false;
    }
    return properties.containsKey('code') && properties.containsKey('message');
  }

  DartType _resolveType(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    if (schema.isEmpty) {
      return const DartType.dynamicType();
    }

    final nullableBranch = _extractNullableBranch(schema);
    if (nullableBranch != null) {
      return _resolveType(
        nullableBranch,
        usage: usage,
        suggestedName: suggestedName,
      ).asNullable();
    }

    final ref = schema[r'$ref'] as String?;
    if (ref != null) {
      return _resolveRefType(ref, usage: usage, suggestedName: suggestedName);
    }

    final unionDescriptor = _discriminatorUnionDescriptorFor(schema);
    if (unionDescriptor != null) {
      return _createInlineUnionType(
        schema,
        descriptor: unionDescriptor,
        usage: usage,
        suggestedName: suggestedName,
      );
    }
    final genericUnionDescriptor = _genericUnionDescriptorFor(schema);
    if (genericUnionDescriptor != null) {
      return _createGenericInlineUnionType(
        schema,
        descriptor: genericUnionDescriptor,
        usage: usage,
        suggestedName: suggestedName,
      );
    }

    final mergedSchema = _mergeComposedSchema(schema);
    if (mergedSchema != null) {
      return _resolveType(
        mergedSchema,
        usage: usage,
        suggestedName: suggestedName,
      );
    }

    if (_isEnumSchema(schema)) {
      return _createInlineEnumType(
        schema,
        usage: usage,
        suggestedName: suggestedName,
      );
    }

    final configuredType = _configuredTypeMapping(schema);
    if (configuredType != null) {
      final mappedType = _dartTypeFromMapping(configuredType.dartType);
      return _schemaAllowsNull(schema) ? mappedType.asNullable() : mappedType;
    }

    final schemaType = _extractTypeValue(schema);
    switch (schemaType) {
      case 'array':
        final itemType = _resolveType(
          _asMap(schema['items']),
          usage: usage,
          suggestedName: '${suggestedName}Item',
        );
        return DartType.list(itemType);
      case 'object':
        final properties =
            (schema['properties'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{};
        final additionalProperties = schema['additionalProperties'];
        if (properties.isNotEmpty) {
          return _createInlineObjectType(
            schema,
            usage: usage,
            suggestedName: suggestedName,
          );
        }
        if (additionalProperties is Map) {
          final valueType = _resolveType(
            additionalProperties.cast<String, dynamic>(),
            usage: usage,
            suggestedName: '${suggestedName}Value',
          );
          return DartType.map(valueType);
        }
        return DartType.map(const DartType.dynamicType());
      case 'integer':
        return const DartType.named('int');
      case 'number':
        final format = schema['format'] as String?;
        return switch (format) {
          'float' || 'double' => const DartType.named('double'),
          _ => const DartType.named('num'),
        };
      case 'boolean':
        return const DartType.named('bool');
      case 'string':
        final format = schema['format'] as String?;
        return switch (format) {
          'date' || 'date-time' => const DartType.named('DateTime'),
          _ => const DartType.named('String'),
        };
      case 'null':
        return const DartType.voidType();
      default:
        return const DartType.objectType();
    }
  }

  DartType _resolveRefType(
    String ref, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    final refName = _refName(ref);
    final schema = _asMap(_schemas[refName]);
    if (schema.isEmpty) {
      _reportUnresolvedRef(
        ref,
        componentKind: 'schema',
        context: suggestedName,
      );
      return const DartType.dynamicType();
    }

    final mappedRefName = config.generation.mappings.models[refName] ?? refName;
    if (_isExcludedModel(refName, mappedName: mappedRefName)) {
      _diagnostics.error(
        'filter.required_model_excluded',
        'A selected operation or model depends on schema `$refName`, which is '
            'excluded by excluded_models. Remove the exclusion or also filter '
            'out the dependent declaration.',
        source: _diagnosticSource,
        location: '#/components/schemas/$refName',
      );
      return const DartType.dynamicType();
    }

    final schemaMapping = config.generation.mappings.schemas[refName];
    if (schemaMapping != null) {
      final mappedType = _dartTypeFromMapping(schemaMapping.dartType);
      return _schemaAllowsNull(schema) ? mappedType.asNullable() : mappedType;
    }

    if (!_requiresNamedModel(schema)) {
      return _resolveType(schema, usage: usage, suggestedName: suggestedName);
    }

    final kind = _modelKindFor(schema);
    final directional =
        kind == ModelKind.object && _hasDirectionalProperties(schema);
    final componentKey = directional ? '$refName:${usage.name}' : refName;
    final variantName = directional
        ? switch (usage) {
            UsageKind.request => '${mappedRefName}Request',
            UsageKind.result => '${mappedRefName}Response',
            UsageKind.shared => mappedRefName,
          }
        : mappedRefName;
    final className = _componentClassNames.putIfAbsent(
      componentKey,
      () => _uniqueClassName(_modelClassName(variantName)),
    );

    final unionDescriptor = kind == ModelKind.unionType
        ? _discriminatorUnionDescriptorFor(schema)
        : null;
    final genericUnionDescriptor =
        kind == ModelKind.unionType && unionDescriptor == null
        ? _genericUnionDescriptorFor(schema)
        : null;
    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: refName,
        kind: kind,
        discriminatorKey: unionDescriptor?.discriminatorKey,
        unionMode: genericUnionDescriptor?.mode ?? UnionMode.discriminated,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);

    if (_componentsInProgress.contains(componentKey)) {
      final recursiveType = DartType.named(className);
      return _schemaAllowsNull(schema)
          ? recursiveType.asNullable()
          : recursiveType;
    }

    _componentsInProgress.add(componentKey);
    try {
      if (kind == ModelKind.enumType) {
        if (model.enumValues.isEmpty) {
          model.enumValues.addAll(_enumValuesFor(schema, enumName: refName));
        }
      } else if (kind == ModelKind.unionType) {
        if (unionDescriptor != null && model.unionCases.isEmpty) {
          model.unionCases.addAll(
            _unionCasesFor(
              unionDescriptor,
              usage: usage,
              suggestedName: refName,
            ),
          );
        } else if (genericUnionDescriptor != null && model.unionCases.isEmpty) {
          model.unionCases.addAll(
            _genericUnionCasesFor(
              genericUnionDescriptor,
              usage: usage,
              suggestedName: refName,
            ),
          );
        }
      } else if (model.fields.isEmpty) {
        model.fields.addAll(
          _fieldsForObject(schema, usage: usage, contextName: refName),
        );
        _populateAdditionalProperties(
          model,
          schema,
          usage: usage,
          contextName: refName,
        );
      }
    } finally {
      _componentsInProgress.remove(componentKey);
    }

    final resolvedType = DartType.named(className);
    return _schemaAllowsNull(schema) ? resolvedType.asNullable() : resolvedType;
  }

  bool _requiresNamedModel(Map<String, dynamic> schema) {
    if (_isEnumSchema(schema)) {
      return true;
    }

    if (_discriminatorUnionDescriptorFor(schema) != null) {
      return true;
    }
    if (_genericUnionDescriptorFor(schema) != null) {
      return true;
    }

    final mergedSchema = _mergeComposedSchema(schema);
    final target = mergedSchema ?? schema;
    final properties =
        (target['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return _extractTypeValue(target) == 'object' && properties.isNotEmpty;
  }

  ModelKind _modelKindFor(Map<String, dynamic> schema) {
    if (_isEnumSchema(schema)) {
      return ModelKind.enumType;
    }
    if (_discriminatorUnionDescriptorFor(schema) != null) {
      return ModelKind.unionType;
    }
    if (_genericUnionDescriptorFor(schema) != null) {
      return ModelKind.unionType;
    }
    return ModelKind.object;
  }

  DartType _createInlineUnionType(
    Map<String, dynamic> schema, {
    required _DiscriminatedUnionDescriptor descriptor,
    required UsageKind usage,
    required String suggestedName,
  }) {
    final branchSignature = descriptor.branches
        .map((branch) => '${branch.refName}:${branch.wireValue}')
        .join(',');
    final signature =
        'union:$suggestedName:${descriptor.discriminatorKey}:$branchSignature';
    final className = _inlineModelNames.putIfAbsent(
      signature,
      () => _uniqueClassName(_modelClassName(suggestedName)),
    );

    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: suggestedName,
        kind: ModelKind.unionType,
        discriminatorKey: descriptor.discriminatorKey,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);

    if (model.unionCases.isEmpty) {
      model.unionCases.addAll(
        _unionCasesFor(descriptor, usage: usage, suggestedName: suggestedName),
      );
    }

    return DartType.named(className);
  }

  DartType _createGenericInlineUnionType(
    Map<String, dynamic> schema, {
    required _GenericUnionDescriptor descriptor,
    required UsageKind usage,
    required String suggestedName,
  }) {
    final branchSignature = descriptor.branches
        .map(
          (branch) =>
              '${branch.originalName}:${branch.matchKind.name}:'
              '${branch.requiredProperties}:${branch.allowedValues}',
        )
        .join(',');
    final signature =
        'union:${descriptor.mode.name}:$suggestedName:$branchSignature';
    final className = _inlineModelNames.putIfAbsent(
      signature,
      () => _uniqueClassName(_modelClassName(suggestedName)),
    );

    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: suggestedName,
        kind: ModelKind.unionType,
        unionMode: descriptor.mode,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);
    if (model.unionCases.isEmpty) {
      model.unionCases.addAll(
        _genericUnionCasesFor(
          descriptor,
          usage: usage,
          suggestedName: suggestedName,
        ),
      );
    }
    return DartType.named(className);
  }

  List<UnionCase> _genericUnionCasesFor(
    _GenericUnionDescriptor descriptor, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    final usedCaseNames = <String, int>{};
    final result = <UnionCase>[];
    for (var index = 0; index < descriptor.branches.length; index += 1) {
      final branch = descriptor.branches[index];
      final baseName = toPascalCase(branch.originalName);
      final nameIndex = (usedCaseNames[baseName] ?? 0) + 1;
      usedCaseNames[baseName] = nameIndex;
      final caseName = nameIndex == 1 ? baseName : '$baseName$nameIndex';
      final branchType = branch.matchKind == UnionMatchKind.nullValue
          ? const DartType.named('Null')
          : _resolveType(
              branch.schema,
              usage: usage,
              suggestedName:
                  '$suggestedName${toPascalCase(branch.originalName)}Variant',
            );
      result.add(
        UnionCase(
          caseName: caseName,
          wireValue: '',
          type: branchType,
          originalName: branch.originalName,
          matchKind: branch.matchKind,
          requiredProperties: branch.requiredProperties,
          allowedValues: branch.allowedValues,
        ),
      );
    }
    return result;
  }

  List<UnionCase> _unionCasesFor(
    _DiscriminatedUnionDescriptor descriptor, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    final usedCaseNames = <String, int>{};
    final cases = <UnionCase>[];

    for (final branch in descriptor.branches) {
      final baseCaseName = toPascalCase(branch.wireValue);
      final nextIndex = (usedCaseNames[baseCaseName] ?? 0) + 1;
      usedCaseNames[baseCaseName] = nextIndex;
      final caseName = nextIndex == 1
          ? baseCaseName
          : '$baseCaseName${nextIndex.toString()}';

      cases.add(
        UnionCase(
          caseName: caseName,
          wireValue: branch.wireValue,
          type: _resolveRefType(
            '#/components/schemas/${branch.refName}',
            usage: usage,
            suggestedName:
                '$suggestedName${toPascalCase(branch.refName)}Variant',
          ),
          originalName: branch.refName,
        ),
      );
    }

    return cases;
  }

  _GenericUnionDescriptor? _genericUnionDescriptorFor(
    Map<String, dynamic> schema,
  ) {
    final materialized = _materializeSchema(schema);
    if (_discriminatorUnionDescriptorFor(materialized) != null) {
      return null;
    }
    final rawBranches = materialized['oneOf'] ?? materialized['anyOf'];
    if (rawBranches is! List || rawBranches.length < 2) {
      return null;
    }
    final mode = materialized['oneOf'] is List
        ? UnionMode.oneOf
        : UnionMode.anyOf;
    if (rawBranches.length == 2) {
      final nullBranches = rawBranches.where(
        (branch) => _extractTypeValue(_asMap(branch)) == 'null',
      );
      if (nullBranches.length == 1) {
        return null;
      }
    }

    final branches = <_GenericUnionBranch>[];
    for (var index = 0; index < rawBranches.length; index += 1) {
      final rawBranch = _asMap(rawBranches[index]);
      if (rawBranch.isEmpty) {
        return null;
      }
      final resolvedBranch = _materializeSchema(rawBranch);
      final rawType = _extractTypeValue(resolvedBranch);
      final matchKind = switch (rawType) {
        'string' => UnionMatchKind.string,
        'integer' => UnionMatchKind.integer,
        'number' => UnionMatchKind.number,
        'boolean' => UnionMatchKind.boolean,
        'object' => UnionMatchKind.object,
        'array' => UnionMatchKind.array,
        'null' => UnionMatchKind.nullValue,
        _ => UnionMatchKind.any,
      };
      final ref = rawBranch[r'$ref'] as String?;
      final title = resolvedBranch['title']?.toString().trim();
      final originalName =
          (ref == null ? null : _refName(ref)) ??
          (title == null || title.isEmpty ? null : title) ??
          '${matchKind.name}${index + 1}';
      final requiredProperties = _stringSet(
        resolvedBranch['required'],
      ).toList(growable: false)..sort();
      final allowedValues = <Object>[
        for (final value
            in (resolvedBranch['enum'] as List?) ?? const <Object>[])
          if (value != null) value as Object,
      ];
      branches.add(
        _GenericUnionBranch(
          schema: rawBranch,
          originalName: originalName,
          matchKind: matchKind,
          requiredProperties: requiredProperties,
          allowedValues: allowedValues,
        ),
      );
    }
    return _GenericUnionDescriptor(mode: mode, branches: branches);
  }

  _DiscriminatedUnionDescriptor? _discriminatorUnionDescriptorFor(
    Map<String, dynamic> schema,
  ) {
    final materialized = _materializeSchema(schema);
    final discriminator = _asMap(materialized['discriminator']);
    final discriminatorKey = discriminator['propertyName'] as String?;
    final normalizedKey = discriminatorKey?.trim();
    if (normalizedKey == null || normalizedKey.isEmpty) {
      return null;
    }

    final rawBranches = materialized['oneOf'] ?? materialized['anyOf'];
    if (rawBranches is! List || rawBranches.length < 2) {
      return null;
    }

    final mapping = _asMap(discriminator['mapping']);
    final inverseMapping = <String, String>{};
    for (final entry in mapping.entries) {
      inverseMapping[_refName(entry.value.toString())] = entry.key;
    }

    final branches = <_DiscriminatedUnionBranch>[];
    for (final rawBranch in rawBranches) {
      final branch = _asMap(rawBranch);
      final ref = branch[r'$ref'] as String?;
      if (ref == null) {
        return null;
      }
      final refName = _refName(ref);
      if (_isSupportedUnionBranch(refName) == false) {
        return null;
      }

      final wireValue =
          inverseMapping[refName] ??
          _inferDiscriminatorValue(refName, normalizedKey) ??
          refName;
      branches.add(
        _DiscriminatedUnionBranch(refName: refName, wireValue: wireValue),
      );
    }

    return _DiscriminatedUnionDescriptor(
      discriminatorKey: normalizedKey,
      branches: branches,
    );
  }

  bool _isSupportedUnionBranch(String refName) {
    final schema = _asMap(_schemas[refName]);
    if (schema.isEmpty) {
      return false;
    }

    final materialized =
        _mergeComposedSchema(schema) ?? _materializeSchema(schema);
    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return _extractTypeValue(materialized) == 'object' && properties.isNotEmpty;
  }

  String? _inferDiscriminatorValue(String refName, String discriminatorKey) {
    final schema = _asMap(_schemas[refName]);
    if (schema.isEmpty) {
      return null;
    }

    final materialized =
        _mergeComposedSchema(schema) ?? _materializeSchema(schema);
    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final discriminatorProperty = _asMap(properties[discriminatorKey]);
    final constValue = discriminatorProperty['const'];
    if (constValue != null) {
      return constValue.toString();
    }

    final enumValues = discriminatorProperty['enum'];
    if (enumValues is List && enumValues.length == 1) {
      return enumValues.first?.toString();
    }

    return null;
  }

  DartType _createInlineObjectType(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    final signature = 'object:$suggestedName';
    final className = _inlineModelNames.putIfAbsent(
      signature,
      () => _uniqueClassName(_modelClassName(suggestedName)),
    );

    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: suggestedName,
        kind: ModelKind.object,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);

    if (model.fields.isEmpty) {
      model.fields.addAll(
        _fieldsForObject(schema, usage: usage, contextName: suggestedName),
      );
      _populateAdditionalProperties(
        model,
        schema,
        usage: usage,
        contextName: suggestedName,
      );
    }

    return DartType.named(className);
  }

  DartType _createInlineEnumType(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String suggestedName,
  }) {
    final signature = 'enum:$suggestedName:${schema['enum']}';
    final className = _inlineModelNames.putIfAbsent(
      signature,
      () => _uniqueClassName(_modelClassName(suggestedName)),
    );

    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: suggestedName,
        kind: ModelKind.enumType,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);
    if (model.enumValues.isEmpty) {
      model.enumValues.addAll(_enumValuesFor(schema, enumName: suggestedName));
    }
    return DartType.named(className);
  }

  Iterable<ModelField> _fieldsForObject(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String contextName,
  }) {
    final materialized =
        _mergeComposedSchema(schema) ?? _materializeSchema(schema);
    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final requiredFields = _stringSet(materialized['required']);
    final fields = <ModelField>[];
    final usedNames = <String, int>{};

    for (final entry in properties.entries) {
      final wireName = entry.key;
      final propertySchema = _asMap(entry.value);
      final readOnly = propertySchema['readOnly'] as bool? ?? false;
      final writeOnly = propertySchema['writeOnly'] as bool? ?? false;
      if (readOnly && writeOnly) {
        _diagnostics.error(
          'openapi.property_read_write_only',
          'Property `$contextName.$wireName` cannot be both readOnly and '
              'writeOnly.',
          source: _diagnosticSource,
          location: '#/components/schemas/$contextName/properties/$wireName',
        );
      }
      if ((usage == UsageKind.request && readOnly) ||
          (usage == UsageKind.result && writeOnly)) {
        continue;
      }

      final fieldType = _resolveType(
        propertySchema,
        usage: usage,
        suggestedName: '$contextName${toPascalCase(wireName)}',
      );
      final isRequired = requiredFields.contains(wireName);
      final requestedFieldName = _mappedNestedName(
        config.generation.mappings.properties,
        <String>[contextName],
        wireName,
      );
      final baseName = _mappedIdentifier(
        requestedFieldName ?? toCamelCase(wireName),
        fallback: 'value',
        mappingKind: 'property',
        mappingSource: '$contextName.$wireName',
        diagnosticLocation:
            '#/components/schemas/$contextName/properties/$wireName',
      );
      final nameIndex = (usedNames[baseName] ?? 0) + 1;
      usedNames[baseName] = nameIndex;
      final fieldName = nameIndex == 1 ? baseName : '$baseName$nameIndex';
      if (nameIndex > 1) {
        _diagnostics.warning(
          'openapi.property_name_collision',
          'Property `$wireName` in model `$contextName` maps to the same Dart '
              'name `$baseName` as another property and was changed to '
              '`$fieldName`.',
          source: _diagnosticSource,
          location: '#/components/schemas/$contextName/properties/$wireName',
        );
      }

      fields.add(
        ModelField(
          name: fieldName,
          wireName: wireName,
          type: isRequired ? fieldType : fieldType.asNullable(),
          required: isRequired,
          schemaNullable: _schemaAllowsNull(propertySchema),
          readOnly: readOnly,
          writeOnly: writeOnly,
          constraints: _schemaConstraints(propertySchema),
          description: _descriptionFor(propertySchema),
          defaultValue: propertySchema['default'],
        ),
      );
    }
    return fields;
  }

  Map<String, Object?> _schemaConstraints(Map<String, dynamic> schema) {
    const keys = <String>[
      'format',
      'minimum',
      'maximum',
      'exclusiveMinimum',
      'exclusiveMaximum',
      'multipleOf',
      'minLength',
      'maxLength',
      'pattern',
      'minItems',
      'maxItems',
      'uniqueItems',
      'minProperties',
      'maxProperties',
    ];
    return <String, Object?>{
      for (final key in keys)
        if (schema.containsKey(key)) key: schema[key],
    };
  }

  void _populateAdditionalProperties(
    ModelSpec model,
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String contextName,
  }) {
    final materialized =
        _mergeComposedSchema(schema) ?? _materializeSchema(schema);
    if (!materialized.containsKey('additionalProperties')) {
      return;
    }
    final rawAdditionalProperties = materialized['additionalProperties'];
    if (rawAdditionalProperties == false) {
      return;
    }
    if (rawAdditionalProperties == true) {
      model.additionalPropertiesType = const DartType.dynamicType();
      return;
    }
    if (rawAdditionalProperties is Map) {
      model.additionalPropertiesType = _resolveType(
        rawAdditionalProperties.cast<String, dynamic>(),
        usage: usage,
        suggestedName: '${contextName}AdditionalProperty',
      );
      return;
    }
    _diagnostics.error(
      'openapi.invalid_additional_properties',
      'additionalProperties for model `$contextName` must be a boolean or a '
          'schema.',
      source: _diagnosticSource,
      location: '#/components/schemas/$contextName/additionalProperties',
    );
  }

  bool _hasDirectionalProperties(Map<String, dynamic> schema) {
    final materialized =
        _mergeComposedSchema(schema) ?? _materializeSchema(schema);
    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return properties.values.any((rawProperty) {
      final property = _asMap(rawProperty);
      return property['readOnly'] == true || property['writeOnly'] == true;
    });
  }

  bool _schemaAllowsNull(
    Map<String, dynamic> schema, [
    Set<String>? visitedRefs,
  ]) {
    if (schema['nullable'] == true || _extractTypeValue(schema) == 'null') {
      return true;
    }
    final rawType = schema['type'];
    if (rawType is List && rawType.any((type) => type.toString() == 'null')) {
      return true;
    }
    for (final key in const <String>['oneOf', 'anyOf']) {
      final branches = schema[key];
      if (branches is List &&
          branches.any(
            (branch) => _extractTypeValue(_asMap(branch)) == 'null',
          )) {
        return true;
      }
    }
    final ref = schema[r'$ref'] as String?;
    if (ref != null) {
      final refName = _refName(ref);
      final visited = visitedRefs ?? <String>{};
      if (visited.add(refName)) {
        final target = _asMap(_schemas[refName]);
        if (target.isNotEmpty && _schemaAllowsNull(target, visited)) {
          return true;
        }
      }
    }
    return false;
  }

  List<EnumValue> _enumValuesFor(
    Map<String, dynamic> schema, {
    required String enumName,
  }) {
    final rawValues = (schema['enum'] as List?) ?? const <dynamic>[];
    final usedNames = <String, int>{};
    final values = <EnumValue>[];

    for (var index = 0; index < rawValues.length; index += 1) {
      final rawValue = rawValues[index];
      final configured = _configuredEnumMapping(enumName, rawValue);
      final extensionMapping = _enumValueExtensionMapping(
        schema,
        rawValue,
        index,
      );
      final requestedName =
          configured?.name ??
          _enumExtensionName(schema, index) ??
          extensionMapping?.name;
      final description =
          configured?.description ??
          _enumExtensionDescription(schema, index) ??
          extensionMapping?.description;
      final baseName = requestedName == null
          ? _enumMemberBaseName(rawValue)
          : _mappedEnumMemberName(
              requestedName,
              enumName: enumName,
              rawValue: rawValue,
            );
      final nextIndex = (usedNames[baseName] ?? 0) + 1;
      usedNames[baseName] = nextIndex;
      final name = nextIndex == 1
          ? baseName
          : '$baseName${nextIndex.toString()}';
      if (nextIndex > 1) {
        _diagnostics.warning(
          'openapi.duplicate_enum_member_name',
          'Multiple values in enum `$enumName` map to `$baseName`; value '
              '`$rawValue` will use member name `$name`.',
          source: _diagnosticSource,
          location: '#/components/schemas/$enumName',
        );
      }
      values.add(
        EnumValue(
          name: name,
          rawValue: rawValue ?? 'null',
          description: description,
        ),
      );
    }

    if (config.generation.models.enumUnknownFallback) {
      const baseName = 'unknown';
      var name = baseName;
      var suffix = 1;
      while (usedNames.containsKey(name)) {
        suffix += 1;
        name = '$baseName$suffix';
      }
      var fallbackRawValue = '__unknown__';
      var rawSuffix = 1;
      while (rawValues.contains(fallbackRawValue)) {
        rawSuffix += 1;
        fallbackRawValue = '__unknown__$rawSuffix';
      }
      values.add(
        EnumValue(
          name: name,
          rawValue: fallbackRawValue,
          description:
              'The server returned an enum value unknown to this client.',
          isFallback: true,
        ),
      );
    }
    return values;
  }

  EnumValueMapping? _configuredEnumMapping(String enumName, Object? rawValue) {
    final mappings = config.generation.models.enumMappings[enumName];
    if (mappings == null || rawValue == null) {
      return null;
    }
    final exact = mappings[rawValue];
    if (exact != null) {
      return exact;
    }

    final textMatches = mappings.entries
        .where((entry) => entry.key.toString() == rawValue.toString())
        .toList(growable: false);
    if (textMatches.length == 1) {
      return textMatches.single.value;
    }
    if (textMatches.length > 1) {
      _diagnostics.warning(
        'config.ambiguous_enum_mapping',
        'Value `$rawValue` in enum `$enumName` matches configuration keys of '
            'multiple types; the mapping will be ignored.',
        source: config.configPath,
        location: '\$.generation.models.enum_mappings.$enumName',
      );
    }
    return null;
  }

  String? _enumExtensionName(Map<String, dynamic> schema, int index) {
    for (final key in const <String>[
      'x-enumNames',
      'x-enum-names',
      'x-enum-varnames',
    ]) {
      final rawNames = schema[key];
      if (rawNames is List && index < rawNames.length) {
        final name = rawNames[index]?.toString().trim();
        if (name != null && name.isNotEmpty) {
          return name;
        }
      }
    }
    return null;
  }

  String? _enumExtensionDescription(Map<String, dynamic> schema, int index) {
    for (final key in const <String>[
      'x-enumDescriptions',
      'x-enum-descriptions',
    ]) {
      final rawDescriptions = schema[key];
      if (rawDescriptions is List && index < rawDescriptions.length) {
        final description = rawDescriptions[index]?.toString().trim();
        if (description != null && description.isNotEmpty) {
          return description;
        }
      }
    }
    return null;
  }

  EnumValueMapping? _enumValueExtensionMapping(
    Map<String, dynamic> schema,
    Object? rawValue,
    int index,
  ) {
    final extension = schema['x-enum-values'];
    if (extension is List && index < extension.length) {
      final rawMapping = extension[index];
      if (rawMapping is String) {
        return EnumValueMapping(name: rawMapping);
      }
      if (rawMapping is Map) {
        final declaredValue = rawMapping['value'];
        if (declaredValue != null &&
            rawValue != null &&
            declaredValue.toString() != rawValue.toString()) {
          return null;
        }
        final name = rawMapping['name']?.toString().trim();
        if (name != null && name.isNotEmpty) {
          return EnumValueMapping(
            name: name,
            description: rawMapping['description']?.toString(),
          );
        }
      }
    }
    if (extension is Map && rawValue != null) {
      final rawMapping = extension[rawValue] ?? extension[rawValue.toString()];
      if (rawMapping is String) {
        return EnumValueMapping(name: rawMapping);
      }
      if (rawMapping is Map) {
        final name = rawMapping['name']?.toString().trim();
        if (name != null && name.isNotEmpty) {
          return EnumValueMapping(
            name: name,
            description: rawMapping['description']?.toString(),
          );
        }
      }
    }
    return null;
  }

  String _mappedEnumMemberName(
    String requestedName, {
    required String enumName,
    required Object? rawValue,
  }) {
    final trimmed = requestedName.trim();
    final sanitized = sanitizeIdentifier(trimmed, fallback: 'value');
    if (sanitized != trimmed) {
      _diagnostics.warning(
        'openapi.enum_member_name_sanitized',
        'Mapped name `$requestedName` in enum `$enumName` is not a valid Dart '
            'identifier and was changed to `$sanitized`.',
        source: _diagnosticSource,
        location: '#/components/schemas/$enumName/enum/$rawValue',
      );
    }
    return sanitized;
  }

  String _enumMemberBaseName(Object? rawValue) {
    final value = rawValue?.toString().trim() ?? 'value';
    if (value.isEmpty) {
      return 'empty';
    }
    if (RegExp(r'^-?\d+$').hasMatch(value)) {
      final normalized = value.startsWith('-')
          ? 'Minus${value.substring(1)}'
          : value;
      return sanitizeIdentifier('value$normalized', fallback: 'value');
    }
    if (value == 'true' || value == 'false') {
      return value;
    }
    return sanitizeIdentifier(toCamelCase(value), fallback: 'value');
  }

  String _modelClassName(String rawName) {
    final prefix = config.generation.models.classPrefix;
    final mappedName = config.generation.mappings.models[rawName] ?? rawName;
    return sanitizeIdentifier(
      '$prefix${toPascalCase(mappedName)}',
      fallback: '${prefix}GeneratedModel',
    );
  }

  String _uniqueClassName(String baseName) {
    final nextIndex = (_classNameUsage[baseName] ?? 0) + 1;
    _classNameUsage[baseName] = nextIndex;
    return nextIndex == 1 ? baseName : '$baseName$nextIndex';
  }

  bool _isBinarySchema(Map<String, dynamic> schema) {
    final materialized = _materializeSchema(schema);
    if (_extractTypeValue(materialized) != 'string') {
      return false;
    }

    final format = materialized['format'] as String?;
    if (format == 'binary' || format == 'base64') {
      return true;
    }

    final contentEncoding = materialized['contentEncoding'] as String?;
    return contentEncoding == 'binary' || contentEncoding == 'base64';
  }

  Map<String, dynamic>? _extractNullableBranch(Map<String, dynamic> schema) {
    if (schema['nullable'] == true) {
      return Map<String, dynamic>.from(schema)..remove('nullable');
    }

    final rawType = schema['type'];
    if (rawType is List) {
      final nonNullTypes = rawType
          .where((item) => item.toString() != 'null')
          .toList();
      if (nonNullTypes.length == 1 && rawType.length == 2) {
        return Map<String, dynamic>.from(schema)..['type'] = nonNullTypes.first;
      }
    }

    for (final key in const <String>['anyOf', 'oneOf']) {
      final items = schema[key];
      if (items is! List || items.length != 2) {
        continue;
      }

      Map<String, dynamic>? nonNullBranch;
      var hasNull = false;
      for (final item in items) {
        final branch = _asMap(item);
        if (_extractTypeValue(branch) == 'null') {
          hasNull = true;
        } else {
          nonNullBranch = branch;
        }
      }

      if (hasNull && nonNullBranch != null) {
        return nonNullBranch;
      }
    }

    return null;
  }

  Map<String, dynamic>? _mergeComposedSchema(Map<String, dynamic> schema) {
    final allOf = schema['allOf'];
    if (allOf is! List || allOf.isEmpty) {
      return null;
    }

    final merged = <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{},
      'required': <String>[],
    };
    final mergedProperties = (merged['properties'] as Map<String, dynamic>);
    final mergedRequired = <String>{};

    for (final item in allOf) {
      final materializedBranch = _materializeSchema(_asMap(item));
      final branch =
          _mergeComposedSchema(materializedBranch) ?? materializedBranch;
      final properties =
          (branch['properties'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      mergedProperties.addAll(properties);
      mergedRequired.addAll(_stringSet(branch['required']));

      if (!merged.containsKey('description') && branch['description'] != null) {
        merged['description'] = branch['description'];
      }
      if (branch.containsKey('additionalProperties')) {
        merged['additionalProperties'] = branch['additionalProperties'];
      }
    }

    final ownProperties =
        (schema['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    mergedProperties.addAll(ownProperties);
    mergedRequired.addAll(_stringSet(schema['required']));
    if (schema.containsKey('additionalProperties')) {
      merged['additionalProperties'] = schema['additionalProperties'];
    }
    if (schema['nullable'] == true) {
      merged['nullable'] = true;
    }

    if (mergedRequired.isNotEmpty) {
      merged['required'] = mergedRequired.toList(growable: false);
    }
    return merged;
  }

  Map<String, dynamic> _materializeSchema(Map<String, dynamic> schema) {
    final ref = schema[r'$ref'] as String?;
    if (ref == null) {
      return schema;
    }

    final refName = _refName(ref);
    final resolved = _asMap(_schemas[refName]);
    if (resolved.isEmpty) {
      _reportUnresolvedRef(ref, componentKind: 'schema');
      return schema;
    }

    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(schema)..remove(r'$ref'),
    );
  }

  bool _isEnumSchema(Map<String, dynamic> schema) {
    return schema['enum'] is List && (schema['enum'] as List).isNotEmpty;
  }

  DartTypeMapping? _configuredTypeMapping(Map<String, dynamic> schema) {
    final schemaType = _extractTypeValue(schema);
    final format = schema['format']?.toString();
    final mappings = config.generation.mappings.types;
    if (format != null && format.isNotEmpty) {
      final exact = mappings['$schemaType:$format'];
      if (exact != null) {
        return exact;
      }
    }
    return mappings[schemaType];
  }

  DartType _dartTypeFromMapping(String rawType) {
    var value = rawType.trim();
    final nullable = value.endsWith('?');
    if (nullable) {
      value = value.substring(0, value.length - 1).trim();
    }
    if (value == 'dynamic') {
      return DartType.dynamicType(nullable: nullable);
    }
    if (value == 'Object') {
      return DartType.objectType(nullable: nullable);
    }
    if (value == 'void') {
      return const DartType.voidType();
    }

    final genericStart = value.indexOf('<');
    String name;
    List<DartType> arguments;
    if (genericStart > 0 && value.endsWith('>')) {
      name = value.substring(0, genericStart).trim();
      final rawArguments = value.substring(genericStart + 1, value.length - 1);
      arguments = _splitGenericTypeArguments(
        rawArguments,
      ).map(_dartTypeFromMapping).toList(growable: false);
    } else {
      name = value;
      arguments = const <DartType>[];
    }
    final sanitizedName = sanitizeIdentifier(name, fallback: 'Object');
    if (sanitizedName != name) {
      _diagnostics.error(
        'config.invalid_dart_type_mapping',
        'Mapped type `$rawType` contains unsupported Dart type name `$name`.',
        source: config.configPath,
        location: r'$.generation.mappings',
      );
      return DartType.objectType(nullable: nullable);
    }
    if (name == 'List' && arguments.length == 1) {
      return DartType.list(arguments.single, nullable: nullable);
    }
    if (name == 'Map' &&
        arguments.length == 2 &&
        arguments.first.kind == TypeKind.named &&
        arguments.first.name == 'String') {
      return DartType.map(arguments.last, nullable: nullable);
    }
    return DartType.named(name, nullable: nullable, arguments: arguments);
  }

  List<String> _splitGenericTypeArguments(String value) {
    final result = <String>[];
    var depth = 0;
    var start = 0;
    for (var index = 0; index < value.length; index += 1) {
      final character = value[index];
      if (character == '<') {
        depth += 1;
      } else if (character == '>') {
        depth -= 1;
      } else if (character == ',' && depth == 0) {
        result.add(value.substring(start, index).trim());
        start = index + 1;
      }
    }
    final last = value.substring(start).trim();
    if (last.isNotEmpty) {
      result.add(last);
    }
    return result;
  }

  String _extractTypeValue(Map<String, dynamic> schema) {
    final rawType = schema['type'];
    if (rawType is String) {
      return rawType;
    }
    if (rawType is List) {
      for (final item in rawType) {
        final type = item.toString();
        if (type != 'null') {
          return type;
        }
      }
    }
    if (schema.containsKey('properties') ||
        schema.containsKey('additionalProperties')) {
      return 'object';
    }
    if (schema.containsKey('items')) {
      return 'array';
    }
    return 'dynamic';
  }

  Set<String> _stringSet(dynamic rawValues) {
    if (rawValues is! List) {
      return const <String>{};
    }
    return rawValues.map((item) => item.toString()).toSet();
  }

  String? _descriptionFor(Map<String, dynamic> schema) {
    return schema['description'] as String? ?? schema['title'] as String?;
  }

  List<ApiServer> _parseServers(
    dynamic rawServers, {
    required String location,
  }) {
    if (rawServers == null) {
      return const <ApiServer>[];
    }
    if (rawServers is! List) {
      _diagnostics.error(
        'openapi.invalid_servers',
        'servers must be an array.',
        source: _diagnosticSource,
        location: location,
      );
      return const <ApiServer>[];
    }
    final result = <ApiServer>[];
    for (var index = 0; index < rawServers.length; index += 1) {
      final server = _asMap(rawServers[index]);
      final rawUrl = server['url']?.toString().trim();
      if (rawUrl == null || rawUrl.isEmpty) {
        _diagnostics.error(
          'openapi.server_url_missing',
          'A server entry does not define a non-empty URL.',
          source: _diagnosticSource,
          location: '$location[$index].url',
        );
        continue;
      }
      final variables =
          (server['variables'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      final resolvedVariables = <String, String>{};
      var resolvedUrl = rawUrl;
      for (final entry in variables.entries) {
        final variable = _asMap(entry.value);
        if (!variable.containsKey('default')) {
          _diagnostics.error(
            'openapi.server_variable_default_missing',
            'Server variable `${entry.key}` does not define the required '
                'default value.',
            source: _diagnosticSource,
            location: '$location[$index].variables.${entry.key}',
          );
          continue;
        }
        final value = variable['default'].toString();
        final allowedValues = variable['enum'];
        if (allowedValues is List &&
            allowedValues.isNotEmpty &&
            !allowedValues.map((item) => item.toString()).contains(value)) {
          _diagnostics.error(
            'openapi.server_variable_default_invalid',
            'Default value `$value` for server variable `${entry.key}` is not '
                'present in its enum.',
            source: _diagnosticSource,
            location: '$location[$index].variables.${entry.key}.default',
          );
        }
        resolvedVariables[entry.key] = value;
        resolvedUrl = resolvedUrl.replaceAll('{${entry.key}}', value);
      }
      if (RegExp(r'\{[^}]+\}').hasMatch(resolvedUrl)) {
        _diagnostics.error(
          'openapi.server_variable_unresolved',
          'Server URL `$rawUrl` still contains a variable that is undeclared '
              'or has no default value.',
          source: _diagnosticSource,
          location: '$location[$index].url',
        );
      }
      result.add(
        ApiServer(
          url: resolvedUrl,
          description: server['description']?.toString(),
          variables: Map<String, String>.unmodifiable(resolvedVariables),
        ),
      );
    }
    return List<ApiServer>.unmodifiable(result);
  }

  Map<String, ApiSecurityScheme> _parseSecuritySchemes(dynamic rawSchemes) {
    if (rawSchemes == null) {
      return const <String, ApiSecurityScheme>{};
    }
    if (rawSchemes is! Map) {
      _diagnostics.error(
        'openapi.invalid_security_schemes',
        'components.securitySchemes must be an object.',
        source: _diagnosticSource,
        location: r'$.components.securitySchemes',
      );
      return const <String, ApiSecurityScheme>{};
    }
    final result = <String, ApiSecurityScheme>{};
    for (final entry in rawSchemes.entries) {
      final name = entry.key.toString();
      final scheme = _asMap(entry.value);
      final rawType = scheme['type']?.toString();
      final type = switch (rawType) {
        'http' => ApiSecuritySchemeType.http,
        'apiKey' => ApiSecuritySchemeType.apiKey,
        'oauth2' => ApiSecuritySchemeType.oauth2,
        'openIdConnect' => ApiSecuritySchemeType.openIdConnect,
        'mutualTLS' => ApiSecuritySchemeType.mutualTls,
        _ => ApiSecuritySchemeType.unknown,
      };
      if (type == ApiSecuritySchemeType.unknown) {
        _diagnostics.warning(
          'openapi.unsupported_security_scheme',
          'Security scheme `$name` with type `${rawType ?? ''}` has no '
              'dedicated integration and will be preserved as metadata.',
          source: _diagnosticSource,
          location: '\$.components.securitySchemes.$name',
        );
      }
      if (type == ApiSecuritySchemeType.apiKey &&
          (scheme['name'] == null ||
              !const <String>{
                'query',
                'header',
                'cookie',
              }.contains(scheme['in']?.toString()))) {
        _diagnostics.error(
          'openapi.invalid_api_key_security_scheme',
          'apiKey scheme `$name` must declare a name and use query, header, '
              'or cookie for in.',
          source: _diagnosticSource,
          location: '\$.components.securitySchemes.$name',
        );
      }
      final httpScheme = scheme['scheme']?.toString().toLowerCase();
      if (type == ApiSecuritySchemeType.http &&
          httpScheme != 'bearer' &&
          httpScheme != 'basic') {
        _diagnostics.warning(
          'openapi.http_auth_requires_custom_interceptor',
          'HTTP authentication scheme `$name` uses `$httpScheme`. Implement '
              'it with a Dio interceptor; its metadata was preserved.',
          source: _diagnosticSource,
          location: '\$.components.securitySchemes.$name.scheme',
        );
      }
      final oauthScopes = <String>{};
      final flows = _asMap(scheme['flows']);
      for (final flow in flows.values) {
        oauthScopes.addAll(_asMap(_asMap(flow)['scopes']).keys);
      }
      result[name] = ApiSecurityScheme(
        name: name,
        type: type,
        scheme: httpScheme,
        bearerFormat: scheme['bearerFormat']?.toString(),
        parameterName: scheme['name']?.toString(),
        location: scheme['in']?.toString(),
        description: scheme['description']?.toString(),
        openIdConnectUrl: scheme['openIdConnectUrl']?.toString(),
        oauthScopes: oauthScopes.toList(growable: false)..sort(),
      );
    }
    return Map<String, ApiSecurityScheme>.unmodifiable(result);
  }

  List<ApiSecurityRequirement> _parseSecurityRequirements(
    dynamic rawRequirements, {
    required String location,
  }) {
    if (rawRequirements == null) {
      return const <ApiSecurityRequirement>[];
    }
    if (rawRequirements is! List) {
      _diagnostics.error(
        'openapi.invalid_security_requirements',
        'security must be an array of Security Requirement objects.',
        source: _diagnosticSource,
        location: location,
      );
      return const <ApiSecurityRequirement>[];
    }
    final result = <ApiSecurityRequirement>[];
    for (var index = 0; index < rawRequirements.length; index += 1) {
      final rawRequirement = rawRequirements[index];
      if (rawRequirement is! Map) {
        _diagnostics.error(
          'openapi.invalid_security_requirement',
          'A Security Requirement entry must be an object.',
          source: _diagnosticSource,
          location: '$location[$index]',
        );
        continue;
      }
      final schemes = <String, List<String>>{};
      for (final entry in rawRequirement.entries) {
        final schemeName = entry.key.toString();
        if (!_parsedSecuritySchemes.containsKey(schemeName)) {
          _diagnostics.error(
            'openapi.unknown_security_scheme',
            'Security Requirement references unknown scheme `$schemeName`.',
            source: _diagnosticSource,
            location: '$location[$index].$schemeName',
          );
        }
        final rawScopes = entry.value;
        if (rawScopes is! List) {
          _diagnostics.error(
            'openapi.invalid_security_scopes',
            'Scopes for scheme `$schemeName` must be an array.',
            source: _diagnosticSource,
            location: '$location[$index].$schemeName',
          );
          schemes[schemeName] = const <String>[];
          continue;
        }
        schemes[schemeName] = rawScopes
            .map((scope) => scope.toString())
            .toList(growable: false);
      }
      result.add(
        ApiSecurityRequirement(
          schemes: Map<String, List<String>>.unmodifiable(schemes),
        ),
      );
    }
    return List<ApiSecurityRequirement>.unmodifiable(result);
  }

  void _validateDocument() {
    final rawVersion = _document['openapi'];
    final version = rawVersion?.toString().trim();
    if (version == null || version.isEmpty) {
      final swaggerVersion = _document['swagger']?.toString();
      if (swaggerVersion != null) {
        _diagnostics.error(
          'openapi.unsupported_version',
          'Detected Swagger $swaggerVersion; this generator supports OpenAPI '
              '3.0 and 3.1.',
          source: _diagnosticSource,
          location: r'$.swagger',
        );
      } else {
        _diagnostics.error(
          'openapi.missing_version',
          'The required `openapi` version field is missing.',
          source: _diagnosticSource,
          location: r'$.openapi',
        );
      }
    } else if (!RegExp(r'^3\.(0|1)\.\d+(?:[-+].*)?$').hasMatch(version)) {
      _diagnostics.error(
        'openapi.unsupported_version',
        'OpenAPI $version is unsupported; supported versions are 3.0.x and '
            '3.1.x.',
        source: _diagnosticSource,
        location: r'$.openapi',
      );
    }

    final info = _document['info'];
    if (info is! Map) {
      _diagnostics.error(
        'openapi.invalid_info',
        'The required `info` object is missing.',
        source: _diagnosticSource,
        location: r'$.info',
      );
    }

    final paths = _document['paths'];
    if (paths != null && paths is! Map) {
      _diagnostics.error(
        'openapi.invalid_paths',
        '`paths` must be an object.',
        source: _diagnosticSource,
        location: r'$.paths',
      );
    } else if (config.generation.api.enabled &&
        (paths is! Map || paths.isEmpty)) {
      _diagnostics.error(
        'openapi.missing_paths',
        'API generation is enabled, but the document has no `paths` to '
            'generate.',
        source: _diagnosticSource,
        location: r'$.paths',
      );
    }

    final components = _document['components'];
    if (components != null && components is! Map) {
      _diagnostics.error(
        'openapi.invalid_components',
        '`components` must be an object.',
        source: _diagnosticSource,
        location: r'$.components',
      );
    }

    if (_document['webhooks'] is Map &&
        (_document['webhooks'] as Map).isNotEmpty) {
      _diagnostics.warning(
        'openapi.webhooks_not_supported',
        'This version does not generate webhooks.',
        source: _diagnosticSource,
        location: r'$.webhooks',
      );
    }

    _validateReferences(_document, r'$');
    _validateUnsupportedOperationFeatures();
    _validateUnsupportedLinks(_document, r'$');
  }

  void _validateUnsupportedLinks(dynamic value, String location) {
    if (value is Map) {
      if (value['links'] is Map && (value['links'] as Map).isNotEmpty) {
        _diagnostics.warning(
          'openapi.links_not_supported',
          'This version preserves response structures but does not generate '
              'call relationships for OpenAPI Link Objects.',
          source: _diagnosticSource,
          location: '$location.links',
        );
      }
      for (final entry in value.entries) {
        _validateUnsupportedLinks(
          entry.value,
          '$location.${entry.key.toString()}',
        );
      }
      return;
    }
    if (value is List) {
      for (var index = 0; index < value.length; index += 1) {
        _validateUnsupportedLinks(value[index], '$location[$index]');
      }
    }
  }

  void _validateReferences(dynamic value, String location) {
    if (value is Map) {
      final ref = value[r'$ref'];
      if (ref is String) {
        if (ref.startsWith('#')) {
          if (_resolveLocalJsonPointer(ref) == null) {
            _diagnostics.error(
              'openapi.unresolved_ref',
              'Unable to resolve local reference `$ref`.',
              source: _diagnosticSource,
              location: '$location.\$ref',
            );
          }
        } else {
          _diagnostics.error(
            'openapi.external_ref_not_bundled',
            'External reference `$ref` was not normalized during loading. '
                'Check the target, network access, and resolver diagnostics.',
            source: _diagnosticSource,
            location: '$location.\$ref',
          );
        }
      }

      for (final entry in value.entries) {
        _validateReferences(entry.value, '$location.${entry.key.toString()}');
      }
      return;
    }
    if (value is List) {
      for (var index = 0; index < value.length; index += 1) {
        _validateReferences(value[index], '$location[$index]');
      }
    }
  }

  Object? _resolveLocalJsonPointer(String ref) {
    if (ref == '#') {
      return _document;
    }
    if (!ref.startsWith('#/')) {
      return null;
    }

    Object? current = _document;
    for (final rawSegment in ref.substring(2).split('/')) {
      final segment = Uri.decodeComponent(
        rawSegment.replaceAll('~1', '/').replaceAll('~0', '~'),
      );
      if (current is Map) {
        if (!current.containsKey(segment)) {
          return null;
        }
        current = current[segment];
        continue;
      }
      if (current is List) {
        final index = int.tryParse(segment);
        if (index == null || index < 0 || index >= current.length) {
          return null;
        }
        current = current[index];
        continue;
      }
      return null;
    }
    return current;
  }

  void _validateUnsupportedOperationFeatures() {
    final paths = _document['paths'];
    if (paths is! Map) {
      return;
    }
    for (final pathEntry in paths.entries) {
      final pathItem = pathEntry.value;
      if (pathItem is! Map) {
        continue;
      }
      for (final method in _httpMethods) {
        final operation = pathItem[method];
        if (operation is! Map) {
          continue;
        }
        final location = '\$.paths.${pathEntry.key}.$method';
        if (operation['callbacks'] is Map &&
            (operation['callbacks'] as Map).isNotEmpty) {
          _diagnostics.warning(
            'openapi.callbacks_not_supported',
            'This version does not generate callbacks.',
            source: _diagnosticSource,
            location: '$location.callbacks',
          );
        }
      }
    }
  }

  void _reportUnresolvedRef(
    String ref, {
    required String componentKind,
    String? context,
  }) {
    final key = '$componentKind:$ref';
    if (!_reportedDiagnosticKeys.add(key)) {
      return;
    }
    _diagnostics.error(
      'openapi.unresolved_$componentKind',
      'Unable to resolve $componentKind reference `$ref`'
          '${context == null ? '' : ' (context: $context)'}.',
      source: _diagnosticSource,
      location: ref,
    );
  }

  Map<String, dynamic> _asMap(dynamic value) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map) {
      return value.cast<String, dynamic>();
    }
    return const <String, dynamic>{};
  }

  String _refName(String ref) {
    final segments = ref.split('/');
    return segments.isEmpty ? ref : segments.last;
  }
}
