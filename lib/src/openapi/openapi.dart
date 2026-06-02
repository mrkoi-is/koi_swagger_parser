import 'dart:io';

import 'package:http/http.dart' as http;
import '../config/config.dart';
import '../preset/preset.dart';
import '../ir/ir.dart';
import '../util/utils.dart';

class LoadedOpenApiDocument {
  const LoadedOpenApiDocument({required this.document, required this.sources});

  final Map<String, dynamic> document;
  final List<String> sources;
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

class OpenApiDocumentLoader {
  const OpenApiDocumentLoader();

  Future<LoadedOpenApiDocument> load(List<String> sources) async {
    var merged = <String, dynamic>{};
    final loadedSources = <String>[];

    for (final source in sources) {
      final content = await _readSource(source);
      final document = decodeStructuredDocument(content);
      merged = merged.isEmpty ? document : deepMergeMaps(merged, document);
      loadedSources.add(source);
    }

    return LoadedOpenApiDocument(document: merged, sources: loadedSources);
  }

  Future<String> _readSource(String source) async {
    if (isHttpUrl(source)) {
      final response = await http.get(Uri.parse(source));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          '拉取 OpenAPI 文档失败: ${response.statusCode}',
          uri: Uri.parse(source),
        );
      }
      return response.body;
    }

    final filePath = source.startsWith('file://')
        ? Uri.parse(source).toFilePath()
        : source;
    return File(filePath).readAsString();
  }
}

class OpenApiDocumentParser {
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

  final KoiSwaggerConfig config;

  late final Map<String, dynamic> _document;
  late final Map<String, dynamic> _schemas;
  late final Map<String, dynamic> _parameters;
  late final Map<String, dynamic> _responses;
  late final Map<String, dynamic> _requestBodies;

  final Map<String, ModelSpec> _models = <String, ModelSpec>{};
  final Map<String, String> _componentClassNames = <String, String>{};
  final Map<String, String> _inlineModelNames = <String, String>{};
  final Set<String> _componentsInProgress = <String>{};
  final Map<String, int> _classNameUsage = <String, int>{};

  ParsedApiDocument parse(LoadedOpenApiDocument loaded) {
    _document = loaded.document;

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

    final operations = <ApiOperation>[];
    final pathItems =
        (_document['paths'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final sortedPaths = pathItems.entries.toList()
      ..sort((left, right) => left.key.compareTo(right.key));

    for (final pathEntry in sortedPaths) {
      final pathItem = _asMap(pathEntry.value);
      final sharedParameters = _resolveParameters(pathItem['parameters']);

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
        );
        if (operation != null) {
          operations.add(operation);
        }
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

    return ParsedApiDocument(
      models: sortedModels,
      operations: operations,
      sourceDocuments: loaded.sources,
    );
  }

  ApiOperation? _parseOperation({
    required String path,
    required String method,
    required Map<String, dynamic> rawOperation,
    required List<Map<String, dynamic>> pathLevelParameters,
  }) {
    final selectedTag = _selectTag(rawOperation['tags']);
    if (selectedTag == null) {
      return null;
    }

    final operationId = rawOperation['operationId'] as String?;
    final methodName = _buildMethodName(operationId, method, path);
    final operationContext =
        '${toPascalCase(selectedTag)}${toPascalCase(methodName)}';

    final mergedParameters = _mergeParameters(
      pathLevelParameters,
      _resolveParameters(rawOperation['parameters']),
    );

    final parameters = mergedParameters
        .map(
          (parameter) =>
              _parseParameter(parameter, operationContext: operationContext),
        )
        .toList(growable: false);

    final requestBody = _parseRequestBody(
      rawOperation['requestBody'],
      operationContext: operationContext,
    );

    final returnType = _parseSuccessReturnType(
      rawOperation['responses'],
      operationContext: operationContext,
    );
    _parseErrorResponseSchemas(
      rawOperation['responses'],
      operationContext: operationContext,
    );

    return ApiOperation(
      path: path,
      method: method.toUpperCase(),
      tag: selectedTag,
      version: _extractVersion(path),
      methodName: methodName,
      returnType: returnType,
      parameters: parameters,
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
    if (includedTags != null && !includedTags.contains(tag)) {
      return false;
    }

    final excludedTags = config.output.excludedTags;
    if (excludedTags != null && excludedTags.contains(tag)) {
      return false;
    }
    return true;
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

  String _extractVersion(String path) {
    final match = RegExp(r'/api/(v\d+)(?:/|$)').firstMatch(path);
    return match?.group(1) ?? 'v1';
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
  }) {
    final wireName = rawParameter['name']?.toString() ?? 'value';
    final location = rawParameter['in']?.toString() ?? 'query';
    final required = location == 'path'
        ? true
        : rawParameter['required'] as bool? ?? false;
    final schema = _extractSchema(rawParameter);
    final defaultValue = schema['default'];
    final resolvedType = _resolveType(
      schema,
      usage: UsageKind.request,
      suggestedName: '$operationContext${toPascalCase(wireName)}Parameter',
    );

    return ApiParameter(
      name: sanitizeIdentifier(toCamelCase(wireName), fallback: 'value'),
      wireName: wireName,
      location: location,
      type: !required && defaultValue == null
          ? resolvedType.asNullable()
          : resolvedType,
      required: required,
      description: rawParameter['description'] as String?,
      defaultValue: defaultValue,
    );
  }

  ApiRequestBody? _parseRequestBody(
    dynamic rawRequestBody, {
    required String operationContext,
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
      );
    }

    final schema = _asMap(content.value['schema']);
    if (schema.isEmpty) {
      return null;
    }

    return ApiRequestBody(
      kind: ApiRequestBodyKind.json,
      type: _resolveType(
        schema,
        usage: UsageKind.request,
        suggestedName: '${operationContext}RequestBody',
      ),
      required: requestBody['required'] as bool? ?? false,
      parameterName: 'body',
      contentType: content.key,
    );
  }

  ApiRequestBody? _parseMultipartRequestBody({
    required MapEntry<String, Map<String, dynamic>> content,
    required Map<String, dynamic> requestBody,
    required String operationContext,
  }) {
    final rawSchema = _asMap(content.value['schema']);
    if (rawSchema.isEmpty) {
      return null;
    }

    final schema =
        _mergeComposedSchema(rawSchema) ?? _materializeSchema(rawSchema);
    final multipartFields = _parseMultipartFields(
      schema,
      operationContext: operationContext,
    );
    if (multipartFields.isEmpty) {
      return null;
    }

    return ApiRequestBody(
      kind: ApiRequestBodyKind.multipart,
      required: requestBody['required'] as bool? ?? false,
      parameterName: 'parts',
      contentType: content.key,
      multipartFields: multipartFields,
    );
  }

  List<ApiMultipartField> _parseMultipartFields(
    Map<String, dynamic> schema, {
    required String operationContext,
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
      final isRequired = requiredFields.contains(wireName);
      final nullableType = isRequired ? type : type.asNullable();

      fields.add(
        ApiMultipartField(
          name: sanitizeIdentifier(toCamelCase(wireName), fallback: 'value'),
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
    return contentType.toLowerCase() == 'multipart/form-data';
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
      return requestBody;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(requestBody)..remove(r'$ref'),
    );
  }

  DartType _parseSuccessReturnType(
    dynamic rawResponses, {
    required String operationContext,
  }) {
    final responseEntries = _successResponseEntries(rawResponses);
    if (responseEntries.isEmpty) {
      return _wrapReturnType(const DartType.voidType());
    }

    final selected = _resolveResponseRef(_asMap(responseEntries.first.value));
    final content = _selectContent(selected['content'] as Map?);
    if (content == null) {
      return _wrapReturnType(const DartType.voidType());
    }

    final schema = _asMap(content.value['schema']);
    if (schema.isEmpty) {
      return _wrapReturnType(const DartType.voidType());
    }

    if (config.generation.api.responseWrapper.detectStandardEnvelope &&
        config.generation.api.responseWrapper.mode ==
            ResponseWrapperMode.externalGeneric) {
      final dataSchema = _extractEnvelopeDataSchema(schema);
      if (dataSchema != null) {
        final innerType = _resolveType(
          dataSchema,
          usage: UsageKind.result,
          suggestedName: '${operationContext}Data',
        );
        return _wrapReturnType(innerType);
      }
    }

    final responseType = _resolveType(
      schema,
      usage: UsageKind.result,
      suggestedName: '${operationContext}Response',
    );
    return _wrapReturnType(responseType);
  }

  void _parseErrorResponseSchemas(
    dynamic rawResponses, {
    required String operationContext,
  }) {
    final responses =
        (rawResponses as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final entries = responses.entries.toList()
      ..sort((left, right) => left.key.compareTo(right.key));

    for (final entry in entries) {
      if (_isSuccessCode(entry.key)) {
        continue;
      }
      final response = _resolveResponseRef(_asMap(entry.value));
      final content = _selectContent(response['content'] as Map?);
      if (content == null) {
        continue;
      }
      final schema = _asMap(content.value['schema']);
      if (schema.isEmpty) {
        continue;
      }
      _resolveType(
        schema,
        usage: UsageKind.shared,
        suggestedName: '$operationContext${entry.key}Error',
      );
    }
  }

  List<MapEntry<String, dynamic>> _successResponseEntries(
    dynamic rawResponses,
  ) {
    final responses =
        (rawResponses as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final entries =
        responses.entries.where((entry) => _isSuccessCode(entry.key)).toList()
          ..sort((left, right) => left.key.compareTo(right.key));
    return entries;
  }

  bool _isSuccessCode(String code) {
    return RegExp(r'^2\d\d$').hasMatch(code) || code == 'default';
  }

  Map<String, dynamic> _resolveResponseRef(Map<String, dynamic> response) {
    final ref = response[r'$ref'] as String?;
    if (ref == null) {
      return response;
    }
    final refName = _refName(ref);
    final resolved = _asMap(_responses[refName]);
    if (resolved.isEmpty) {
      return response;
    }
    return deepMergeMaps(
      resolved,
      Map<String, dynamic>.from(response)..remove(r'$ref'),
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

    final first = content.entries.first;
    return MapEntry(first.key, _asMap(first.value));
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

    final first = content.entries.first;
    return MapEntry(first.key, _asMap(first.value));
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

  DartType _wrapReturnType(DartType innerType) {
    if (config.generation.api.responseWrapper.mode !=
        ResponseWrapperMode.externalGeneric) {
      return innerType;
    }

    final wrapperClass =
        config.generation.api.responseWrapper.externalClassName ?? 'BaseResult';
    return DartType.named(wrapperClass, arguments: <DartType>[innerType]);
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
      return const DartType.dynamicType();
    }

    if (!_requiresNamedModel(schema)) {
      return _resolveType(schema, usage: usage, suggestedName: suggestedName);
    }

    final className = _componentClassNames.putIfAbsent(
      refName,
      () => _uniqueClassName(_modelClassName(refName)),
    );

    final kind = _modelKindFor(schema);
    final unionDescriptor = kind == ModelKind.unionType
        ? _discriminatorUnionDescriptorFor(schema)
        : null;
    final model = _models.putIfAbsent(
      className,
      () => ModelSpec(
        name: className,
        originalName: refName,
        kind: kind,
        discriminatorKey: unionDescriptor?.discriminatorKey,
        description: _descriptionFor(schema),
      ),
    );
    model.usages.add(usage);

    if (_componentsInProgress.contains(refName)) {
      return DartType.named(className);
    }

    _componentsInProgress.add(refName);
    try {
      if (kind == ModelKind.enumType) {
        if (model.enumValues.isEmpty) {
          model.enumValues.addAll(_enumValuesFor(schema));
        }
      } else if (kind == ModelKind.unionType) {
        final descriptor = unionDescriptor;
        if (descriptor != null && model.unionCases.isEmpty) {
          model.unionCases.addAll(
            _unionCasesFor(descriptor, usage: usage, suggestedName: refName),
          );
        }
      } else if (model.fields.isEmpty) {
        model.fields.addAll(
          _fieldsForObject(schema, usage: usage, contextName: refName),
        );
      }
    } finally {
      _componentsInProgress.remove(refName);
    }

    return DartType.named(className);
  }

  bool _requiresNamedModel(Map<String, dynamic> schema) {
    if (_isEnumSchema(schema)) {
      return true;
    }

    if (_discriminatorUnionDescriptorFor(schema) != null) {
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
      model.enumValues.addAll(_enumValuesFor(schema));
    }
    return DartType.named(className);
  }

  Iterable<ModelField> _fieldsForObject(
    Map<String, dynamic> schema, {
    required UsageKind usage,
    required String contextName,
  }) {
    final materialized = _mergeComposedSchema(schema) ?? schema;
    final properties =
        (materialized['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final requiredFields = _stringSet(materialized['required']);

    return properties.entries.map((entry) {
      final wireName = entry.key;
      final propertySchema = _asMap(entry.value);
      final fieldType = _resolveType(
        propertySchema,
        usage: usage,
        suggestedName: '$contextName${toPascalCase(wireName)}',
      );
      final isRequired = requiredFields.contains(wireName);

      return ModelField(
        name: sanitizeIdentifier(toCamelCase(wireName), fallback: 'value'),
        wireName: wireName,
        type: isRequired ? fieldType : fieldType.asNullable(),
        required: isRequired,
        description: _descriptionFor(propertySchema),
        defaultValue: propertySchema['default'],
      );
    });
  }

  List<EnumValue> _enumValuesFor(Map<String, dynamic> schema) {
    final rawValues = (schema['enum'] as List?) ?? const <dynamic>[];
    final usedNames = <String, int>{};
    final values = <EnumValue>[];

    for (final rawValue in rawValues) {
      final baseName = _enumMemberBaseName(rawValue);
      final nextIndex = (usedNames[baseName] ?? 0) + 1;
      usedNames[baseName] = nextIndex;
      final name = nextIndex == 1
          ? baseName
          : '$baseName${nextIndex.toString()}';
      values.add(EnumValue(name: name, rawValue: rawValue ?? 'null'));
    }
    return values;
  }

  String _enumMemberBaseName(Object? rawValue) {
    final value = rawValue?.toString().trim() ?? 'value';
    if (value.isEmpty) {
      return 'empty';
    }
    if (RegExp(r'^-?\d+$').hasMatch(value)) {
      final normalized = value.replaceFirst('-', 'Minus');
      return sanitizeIdentifier(
        'value${toPascalCase(normalized)}',
        fallback: 'value',
      );
    }
    if (value == 'true' || value == 'false') {
      return value;
    }
    return sanitizeIdentifier(toCamelCase(value), fallback: 'value');
  }

  String _modelClassName(String rawName) {
    final prefix = config.generation.models.classPrefix;
    return sanitizeIdentifier(
      '$prefix${toPascalCase(rawName)}',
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
      final branch = _materializeSchema(_asMap(item));
      final properties =
          (branch['properties'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      mergedProperties.addAll(properties);
      mergedRequired.addAll(_stringSet(branch['required']));

      if (!merged.containsKey('description') && branch['description'] != null) {
        merged['description'] = branch['description'];
      }
    }

    final ownProperties =
        (schema['properties'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    mergedProperties.addAll(ownProperties);
    mergedRequired.addAll(_stringSet(schema['required']));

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
