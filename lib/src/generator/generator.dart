import 'package:path/path.dart' as p;

import '../config/config.dart';
import '../ir/ir.dart';
import '../util/utils.dart';

/// Renders the parsed OpenAPI intermediate representation as Dart sources.
class DartGenerator {
  /// Creates a renderer configured by [config].
  DartGenerator(this.config);

  /// Generation settings and output paths used for this render pass.
  final KoiSwaggerConfig config;
  late Map<String, ModelSpec> _modelIndex;

  /// Renders [document] into a deterministic bundle of generated files.
  GeneratedBundle generate(ParsedApiDocument document) {
    _modelIndex = document.models;
    final files = <GeneratedFile>[];

    final modelFiles = <String, String>{};
    for (final model in document.models.values) {
      modelFiles[model.name] = p.join(
        _modelCategoryDirectory(model.category),
        '${_modelFileStem(model)}.dart',
      );
    }

    if (config.generation.models.enabled) {
      for (final model in document.models.values) {
        final relativePath = modelFiles[model.name]!;
        final absolutePath = p.join(config.output.modelsDir, relativePath);
        files.add(
          GeneratedFile(
            path: absolutePath,
            content: _renderModelFile(
              model,
              relativePath: relativePath,
              modelFiles: modelFiles,
            ),
          ),
        );
      }

      files.addAll(_buildModelIndexFiles(document.models.values, modelFiles));
    }

    if (config.generation.api.enabled) {
      files.addAll(_buildApiFiles(document));
    }

    return GeneratedBundle(
      files: files,
      operationsCount: document.operations.length,
      modelsCount: document.models.length,
    );
  }

  List<GeneratedFile> _buildModelIndexFiles(
    Iterable<ModelSpec> models,
    Map<String, String> modelFiles,
  ) {
    final files = <GeneratedFile>[];
    final groups = <ModelCategory, List<ModelSpec>>{
      ModelCategory.request: <ModelSpec>[],
      ModelCategory.result: <ModelSpec>[],
      ModelCategory.shared: <ModelSpec>[],
      ModelCategory.enums: <ModelSpec>[],
    };

    for (final model in models) {
      groups[model.category]!.add(model);
    }

    for (final entry in groups.entries) {
      final exports =
          entry.value
              .map(
                (model) => "export '${p.basename(modelFiles[model.name]!)}';",
              )
              .toList(growable: false)
            ..sort();

      final directory = _modelCategoryDirectory(entry.key);
      files.add(
        GeneratedFile(
          path: p.join(config.output.modelsDir, directory, 'index.dart'),
          content: _simpleLibraryFile(exports),
        ),
      );
    }

    files.add(
      GeneratedFile(
        path: p.join(config.output.modelsDir, 'api_models.dart'),
        content: _simpleLibraryFile(const <String>[
          "export 'request/index.dart';",
          "export 'result/index.dart';",
          "export 'shared/index.dart';",
          "export 'enums/index.dart';",
        ]),
      ),
    );

    files.add(
      GeneratedFile(
        path: p.join(config.output.modelsDir, 'index.dart'),
        content: _simpleLibraryFile(const <String>[
          "export 'api_models.dart';",
        ]),
      ),
    );

    return files;
  }

  List<GeneratedFile> _buildApiFiles(ParsedApiDocument document) {
    if (!config.generation.api.useRetrofit) {
      throw UnsupportedError(
        'This version supports only Retrofit API generation.',
      );
    }

    final operations = document.operations;
    final defaultBaseUrl = document.servers.firstOrNull?.url;
    final grouped = <String, Map<String, List<ApiOperation>>>{};
    for (final operation in operations) {
      final versionGroup = grouped.putIfAbsent(
        operation.version,
        () => <String, List<ApiOperation>>{},
      );
      final groupKey = config.output.splitByTags ? operation.tag : 'api';
      versionGroup.putIfAbsent(groupKey, () => <ApiOperation>[]).add(operation);
    }

    final files = <GeneratedFile>[];
    final versionImports = <String>[];
    final clientFields = <String>[];

    final sortedVersions = grouped.keys.toList()..sort();
    for (final version in sortedVersions) {
      final groups = grouped[version]!;
      final apiExports = <String>[];
      final sortedGroupKeys = groups.keys.toList()..sort();

      for (final groupKey in sortedGroupKeys) {
        final apiFileName = _apiFileName(groupKey, version);
        final apiClassName = _apiClassName(groupKey, version);
        final absolutePath = p.join(config.output.apiDir, version, apiFileName);

        final sortedOperations = groups[groupKey]!
          ..sort((left, right) {
            final pathCompare = left.path.compareTo(right.path);
            if (pathCompare != 0) {
              return pathCompare;
            }
            return left.method.compareTo(right.method);
          });

        files.add(
          GeneratedFile(
            path: absolutePath,
            content: _renderApiFile(
              operations: sortedOperations,
              version: version,
              className: apiClassName,
              fileName: apiFileName,
              defaultBaseUrl: defaultBaseUrl,
            ),
          ),
        );
        apiExports.add("export '$apiFileName';");

        final propertyName = _clientPropertyName(groupKey, version);
        clientFields.add(
          '  late final $version.$apiClassName $propertyName = '
          '$version.$apiClassName(_dio, baseUrl: baseUrl);',
        );
      }

      files.add(
        GeneratedFile(
          path: p.join(config.output.apiDir, version, 'index.dart'),
          content: _simpleLibraryFile(apiExports..sort()),
        ),
      );
      versionImports.add("import '$version/index.dart' as $version;");
    }

    final clientFileName =
        '${toSnakeCase(config.generation.api.client.fileName)}.dart';
    files.add(
      GeneratedFile(
        path: p.join(config.output.apiDir, clientFileName),
        content: _renderClientFile(
          versionImports: versionImports,
          clientFields: clientFields,
          defaultBaseUrl: defaultBaseUrl,
          securitySchemes: document.securitySchemes,
          operations: operations,
        ),
      ),
    );

    final rootExports = <String>[
      "export '$clientFileName';",
      for (final version in sortedVersions) "export '$version/index.dart';",
    ];
    files.add(
      GeneratedFile(
        path: p.join(config.output.apiDir, 'index.dart'),
        content: _simpleLibraryFile(rootExports),
      ),
    );

    return files;
  }

  String _renderModelFile(
    ModelSpec model, {
    required String relativePath,
    required Map<String, String> modelFiles,
  }) {
    switch (model.kind) {
      case ModelKind.enumType:
        return _renderEnumFile(model);
      case ModelKind.unionType:
        return _renderUnionFile(
          model,
          relativePath: relativePath,
          modelFiles: modelFiles,
        );
      case ModelKind.object:
        if (model.additionalPropertiesType != null) {
          return _renderExtensibleObjectModelFile(
            model,
            relativePath: relativePath,
            modelFiles: modelFiles,
          );
        }
        return _renderObjectModelFile(
          model,
          relativePath: relativePath,
          modelFiles: modelFiles,
        );
    }
  }

  String _renderExtensibleObjectModelFile(
    ModelSpec model, {
    required String relativePath,
    required Map<String, String> modelFiles,
  }) {
    final currentDir = p.dirname(relativePath);
    final candidateNames = modelFiles.keys.toSet();
    final imports = <String>{};
    final referencedTypes = <DartType>[
      for (final field in model.fields) field.type,
      model.additionalPropertiesType!,
    ];
    for (final type in referencedTypes) {
      final referencedNames = type.collectReferencedNames(candidateNames)
        ..remove(model.name);
      for (final referencedName in referencedNames) {
        final targetPath = modelFiles[referencedName]!;
        final importPath = p
            .relative(targetPath, from: currentDir)
            .replaceAll('\\', '/');
        imports.add("import '$importPath';");
      }
    }
    _addExternalTypeImports(imports, referencedTypes);

    final extrasName = _additionalPropertiesFieldName(model);
    final extrasType = model.additionalPropertiesType!.render();
    final helperStem = '_${toCamelCase(model.name)}';
    final fieldLines = <String>[];
    for (final field in model.fields) {
      if (field.description != null && field.description!.trim().isNotEmpty) {
        fieldLines.addAll(_docComment(field.description!, prefix: '    '));
      }
      if (field.constraints.isNotEmpty) {
        fieldLines.add(
          '    /// Constraints: ${_renderConstraints(field.constraints)}',
        );
      }
      final jsonKeyArguments = _jsonKeyArgumentsForField(field);
      if (jsonKeyArguments.isNotEmpty) {
        fieldLines.add('    @JsonKey(${jsonKeyArguments.join(', ')})');
      }
      final defaultValue = _defaultExpressionFor(field);
      if (defaultValue != null) {
        fieldLines.add('    @Default($defaultValue)');
      }
      final requiredPrefix = defaultValue == null && field.required
          ? 'required '
          : '';
      fieldLines.add(
        '    $requiredPrefix${field.type.render()} ${field.name},',
      );
    }
    fieldLines
      ..add(
        '    @JsonKey('
        'readValue: ${helperStem}ReadAdditionalProperties, '
        'includeToJson: false)',
      )
      ..add(
        '    @Default(<String, $extrasType>{}) '
        'Map<String, $extrasType> $extrasName,',
      );

    final jsonSerializable = config.generation.models.jsonSerializable;
    final fileStem = p.basenameWithoutExtension(relativePath);
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln('// ignore_for_file: type=lint, invalid_annotation_target')
      ..writeln()
      ..writeln("import 'package:freezed_annotation/freezed_annotation.dart';");
    if (imports.isNotEmpty) {
      buffer.writeln();
      final sortedImports = imports.toList()..sort();
      for (final import in sortedImports) {
        buffer.writeln(import);
      }
    }
    buffer
      ..writeln()
      ..writeln("part '$fileStem.freezed.dart';")
      ..writeln("part '$fileStem.g.dart';")
      ..writeln();
    if (model.description != null && model.description!.trim().isNotEmpty) {
      for (final line in _docComment(model.description!)) {
        buffer.writeln(line);
      }
    }
    buffer
      ..writeln('@freezed')
      ..writeln('abstract class ${model.name} with _\$${model.name} {')
      ..writeln('  const ${model.name}._();')
      ..writeln()
      ..writeln(
        '  @JsonSerializable('
        'checked: ${jsonSerializable.checked}, '
        'explicitToJson: ${jsonSerializable.explicitToJson}, '
        'includeIfNull: ${jsonSerializable.includeIfNull}, '
        'createToJson: false)',
      )
      ..writeln('  const factory ${model.name}({');
    for (final line in fieldLines) {
      buffer.writeln(line);
    }
    buffer
      ..writeln('  }) = _${model.name};')
      ..writeln()
      ..writeln(
        '  factory ${model.name}.fromJson(Map<String, dynamic> json) => '
        '_\$${model.name}FromJson(json);',
      )
      ..writeln()
      ..writeln(
        '  Map<String, dynamic> toJson() => '
        '_\$${model.name}ToJson(this);',
      )
      ..writeln('}')
      ..writeln()
      ..writeln(
        'Map<String, dynamic> _\$${model.name}ToJson('
        '${model.name} instance) {',
      )
      ..writeln('  final result = <String, dynamic>{};')
      ..writeln('  for (final entry in instance.$extrasName.entries) {')
      ..writeln(
        '    result[entry.key] = ${helperStem}ToJsonValue(entry.value);',
      )
      ..writeln('  }');
    for (final field in model.fields) {
      final shouldIncludeNull =
          config.generation.models.jsonSerializable.includeIfNull ||
          (field.required && field.schemaNullable);
      if (!shouldIncludeNull && field.type.nullable) {
        buffer.writeln('  if (instance.${field.name} != null) {');
        buffer.writeln(
          "    result['${escapeDartString(field.wireName)}'] = "
          '${helperStem}ToJsonValue(instance.${field.name});',
        );
        buffer.writeln('  }');
      } else {
        buffer.writeln(
          "  result['${escapeDartString(field.wireName)}'] = "
          '${helperStem}ToJsonValue(instance.${field.name});',
        );
      }
    }
    buffer
      ..writeln('  return result;')
      ..writeln('}')
      ..writeln()
      ..writeln(
        'Object? ${helperStem}ReadAdditionalProperties('
        'Map<dynamic, dynamic> json, String _) {',
      )
      ..writeln('  const knownKeys = <String>{');
    for (final field in model.fields) {
      buffer.writeln("    '${escapeDartString(field.wireName)}',");
    }
    buffer
      ..writeln('  };')
      ..writeln('  return <String, dynamic>{')
      ..writeln('    for (final entry in json.entries)')
      ..writeln('      if (!knownKeys.contains(entry.key.toString()))')
      ..writeln('        entry.key.toString(): entry.value,')
      ..writeln('  };')
      ..writeln('}')
      ..writeln()
      ..writeln('Object? ${helperStem}ToJsonValue(Object? value) {')
      ..writeln('  if (value == null || value is String ||')
      ..writeln('      value is num || value is bool) {')
      ..writeln('    return value;')
      ..writeln('  }')
      ..writeln('  if (value is DateTime) {')
      ..writeln('    return value.toIso8601String();')
      ..writeln('  }')
      ..writeln('  if (value is Iterable) {')
      ..writeln(
        '    return value.map(${helperStem}ToJsonValue).toList(growable: false);',
      )
      ..writeln('  }')
      ..writeln('  if (value is Map) {')
      ..writeln('    return value.map(')
      ..writeln(
        '      (key, item) => MapEntry('
        'key.toString(), ${helperStem}ToJsonValue(item)),',
      )
      ..writeln('    );')
      ..writeln('  }')
      ..writeln('  return (value as dynamic).toJson();')
      ..writeln('}');
    return buffer.toString();
  }

  String _additionalPropertiesFieldName(ModelSpec model) {
    final usedNames = model.fields.map((field) => field.name).toSet();
    var candidate = 'additionalProperties';
    var suffix = 1;
    while (usedNames.contains(candidate)) {
      suffix += 1;
      candidate = 'additionalProperties$suffix';
    }
    return candidate;
  }

  List<String> _jsonKeyArgumentsForField(ModelField field) {
    final arguments = <String>[];
    if (field.name != field.wireName) {
      arguments.add("name: '${escapeDartString(field.wireName)}'");
    }
    if (field.required && field.defaultValue == null) {
      arguments.add('required: true');
    }
    if (!field.schemaNullable && field.defaultValue == null) {
      arguments.add('disallowNullValue: true');
    }
    if (field.required && field.schemaNullable) {
      arguments.add('includeIfNull: true');
    }
    final enumFallback = _enumFallbackForType(field.type);
    if (enumFallback != null) {
      arguments.add(
        'unknownEnumValue: '
        '${enumFallback.model.name}.${enumFallback.value.name}',
      );
    }
    return arguments;
  }

  String _renderObjectModelFile(
    ModelSpec model, {
    required String relativePath,
    required Map<String, String> modelFiles,
  }) {
    final currentDir = p.dirname(relativePath);
    final candidateNames = modelFiles.keys.toSet();
    final imports = <String>{};
    for (final field in model.fields) {
      final referencedNames = field.type.collectReferencedNames(candidateNames)
        ..remove(model.name);
      for (final referencedName in referencedNames) {
        final targetPath = modelFiles[referencedName]!;
        final importPath = p
            .relative(targetPath, from: currentDir)
            .replaceAll('\\', '/');
        imports.add("import '$importPath';");
      }
    }
    _addExternalTypeImports(imports, model.fields.map((field) => field.type));

    final jsonSerializable = config.generation.models.jsonSerializable;
    final fieldLines = <String>[];
    for (final field in model.fields) {
      final description = field.description;
      if (description != null && description.trim().isNotEmpty) {
        fieldLines.addAll(_docComment(description, prefix: '    '));
      }
      if (field.constraints.isNotEmpty) {
        fieldLines.add(
          '    /// Constraints: ${_renderConstraints(field.constraints)}',
        );
      }

      final annotations = <String>[];
      final jsonKeyArguments = _jsonKeyArgumentsForField(field);
      if (jsonKeyArguments.isNotEmpty) {
        annotations.add('@JsonKey(${jsonKeyArguments.join(', ')})');
      }

      final defaultValue = _defaultExpressionFor(field);
      if (defaultValue != null) {
        annotations.add('@Default($defaultValue)');
      }

      for (final annotation in annotations) {
        fieldLines.add('    $annotation');
      }

      final parameterPrefix = defaultValue == null && field.required
          ? 'required '
          : '';
      fieldLines.add(
        '    $parameterPrefix${field.type.render()} ${field.name},',
      );
    }

    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln('// ignore_for_file: type=lint, invalid_annotation_target')
      ..writeln()
      ..writeln("import 'package:freezed_annotation/freezed_annotation.dart';");

    if (imports.isNotEmpty) {
      buffer.writeln();
      final sortedImports = imports.toList()..sort();
      for (final import in sortedImports) {
        buffer.writeln(import);
      }
    }

    final fileStem = p.basenameWithoutExtension(relativePath);
    buffer
      ..writeln()
      ..writeln("part '$fileStem.freezed.dart';")
      ..writeln("part '$fileStem.g.dart';")
      ..writeln();

    if (model.description != null && model.description!.trim().isNotEmpty) {
      for (final line in _docComment(model.description!)) {
        buffer.writeln(line);
      }
    }

    buffer
      ..writeln('@freezed')
      ..writeln('abstract class ${model.name} with _\$${model.name} {')
      ..writeln(
        '  @JsonSerializable('
        'checked: ${jsonSerializable.checked}, '
        'explicitToJson: ${jsonSerializable.explicitToJson}, '
        'includeIfNull: ${jsonSerializable.includeIfNull})',
      )
      ..writeln('  const factory ${model.name}({');

    for (final line in fieldLines) {
      buffer.writeln(line);
    }

    buffer
      ..writeln('  }) = _${model.name};')
      ..writeln()
      ..writeln(
        '  factory ${model.name}.fromJson(Map<String, dynamic> json) => '
        '_\$${model.name}FromJson(json);',
      )
      ..writeln()
      ..writeln('  Map<String, dynamic> toJson();')
      ..writeln('}');

    return buffer.toString();
  }

  String _renderUnionFile(
    ModelSpec model, {
    required String relativePath,
    required Map<String, String> modelFiles,
  }) {
    if (model.unionMode != UnionMode.discriminated) {
      return _renderGenericUnionFile(
        model,
        relativePath: relativePath,
        modelFiles: modelFiles,
      );
    }
    final currentDir = p.dirname(relativePath);
    final candidateNames = modelFiles.keys.toSet();
    final imports = <String>{};
    for (final unionCase in model.unionCases) {
      final referencedNames = unionCase.type.collectReferencedNames(
        candidateNames,
      )..remove(model.name);
      for (final referencedName in referencedNames) {
        final targetPath = modelFiles[referencedName]!;
        final importPath = p
            .relative(targetPath, from: currentDir)
            .replaceAll('\\', '/');
        imports.add("import '$importPath';");
      }
    }
    _addExternalTypeImports(
      imports,
      model.unionCases.map((unionCase) => unionCase.type),
    );

    final discriminatorKey = model.discriminatorKey ?? 'type';
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln('// ignore_for_file: type=lint, unnecessary_cast')
      ..writeln();

    if (imports.isNotEmpty) {
      final sortedImports = imports.toList()..sort();
      for (final import in sortedImports) {
        buffer.writeln(import);
      }
      buffer.writeln();
    }

    if (model.description != null && model.description!.trim().isNotEmpty) {
      for (final line in _docComment(model.description!)) {
        buffer.writeln(line);
      }
    }

    buffer
      ..writeln('sealed class ${model.name} {')
      ..writeln('  const ${model.name}();')
      ..writeln()
      ..writeln('  factory ${model.name}.fromJson(Map<String, dynamic> json) {')
      ..writeln(
        "    final discriminator = json['${escapeDartString(discriminatorKey)}'];",
      )
      ..writeln('    switch (discriminator) {');

    for (final unionCase in model.unionCases) {
      buffer
        ..writeln('      case ${_dartLiteral(unionCase.wireValue)}:')
        ..writeln(
          '        return ${model.name}${unionCase.caseName}('
          '${unionCase.type.render()}.fromJson(json));',
        );
    }

    buffer
      ..writeln('      default:')
      ..writeln(
        "        throw ArgumentError.value(discriminator, '$discriminatorKey', 'Unsupported discriminator for ${model.name}.');",
      )
      ..writeln('    }')
      ..writeln('  }')
      ..writeln()
      ..writeln('  Map<String, dynamic> toJson();')
      ..writeln('}')
      ..writeln();

    for (final unionCase in model.unionCases) {
      buffer
        ..writeln(
          'final class ${model.name}${unionCase.caseName} extends ${model.name} {',
        )
        ..writeln('  const ${model.name}${unionCase.caseName}(this.value);')
        ..writeln()
        ..writeln('  final ${unionCase.type.render()} value;')
        ..writeln()
        ..writeln('  @override')
        ..writeln('  Map<String, dynamic> toJson() => value.toJson();')
        ..writeln('}')
        ..writeln();
    }

    return '${buffer.toString().trimRight()}\n';
  }

  String _renderGenericUnionFile(
    ModelSpec model, {
    required String relativePath,
    required Map<String, String> modelFiles,
  }) {
    final currentDir = p.dirname(relativePath);
    final candidateNames = modelFiles.keys.toSet();
    final imports = <String>{};
    for (final unionCase in model.unionCases) {
      final referencedNames = unionCase.type.collectReferencedNames(
        candidateNames,
      )..remove(model.name);
      for (final referencedName in referencedNames) {
        final targetPath = modelFiles[referencedName]!;
        final importPath = p
            .relative(targetPath, from: currentDir)
            .replaceAll('\\', '/');
        imports.add("import '$importPath';");
      }
    }
    _addExternalTypeImports(
      imports,
      model.unionCases.map((unionCase) => unionCase.type),
    );

    final helperName = '_${toCamelCase(model.name)}UnionToJsonValue';
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln('// ignore_for_file: type=lint, unnecessary_cast')
      ..writeln();
    if (imports.isNotEmpty) {
      final sortedImports = imports.toList()..sort();
      for (final import in sortedImports) {
        buffer.writeln(import);
      }
      buffer.writeln();
    }
    if (model.description != null && model.description!.trim().isNotEmpty) {
      for (final line in _docComment(model.description!)) {
        buffer.writeln(line);
      }
    }

    buffer
      ..writeln('sealed class ${model.name} {')
      ..writeln('  const ${model.name}();')
      ..writeln()
      ..writeln('  factory ${model.name}.fromJson(Object? json) {')
      ..writeln('    final matches = <${model.name}>[];');
    for (final unionCase in model.unionCases) {
      final predicate = _unionCasePredicate(unionCase, 'json');
      final decode = _unionDecodeExpression(unionCase.type, 'json');
      buffer
        ..writeln('    if ($predicate) {')
        ..writeln('      try {')
        ..writeln(
          '        matches.add('
          '${model.name}${unionCase.caseName}($decode));',
        )
        ..writeln('      } on Object {')
        ..writeln(
          '        // Structural validation failed; try the next union branch.',
        )
        ..writeln('      }')
        ..writeln('    }');
    }
    if (model.unionMode == UnionMode.oneOf) {
      buffer
        ..writeln('    if (matches.length != 1) {')
        ..writeln(
          "      throw FormatException('Expected exactly one ${model.name} "
          "branch, matched \${matches.length}.', json);",
        )
        ..writeln('    }')
        ..writeln('    return matches.single;');
    } else {
      buffer
        ..writeln('    if (matches.isEmpty) {')
        ..writeln(
          "      throw FormatException('No ${model.name} anyOf branch "
          "matched.', json);",
        )
        ..writeln('    }')
        ..writeln(
          '    return ${model.name}AnyOf('
          'List<${model.name}>.unmodifiable(matches), json);',
        );
    }
    buffer
      ..writeln('  }')
      ..writeln()
      ..writeln('  Object? toJson();')
      ..writeln('}')
      ..writeln();

    for (final unionCase in model.unionCases) {
      buffer
        ..writeln(
          'final class ${model.name}${unionCase.caseName} '
          'extends ${model.name} {',
        )
        ..writeln('  const ${model.name}${unionCase.caseName}(this.value);')
        ..writeln()
        ..writeln('  final ${unionCase.type.render()} value;')
        ..writeln()
        ..writeln('  @override')
        ..writeln('  Object? toJson() => $helperName(value);')
        ..writeln('}')
        ..writeln();
    }
    if (model.unionMode == UnionMode.anyOf) {
      buffer
        ..writeln('final class ${model.name}AnyOf extends ${model.name} {')
        ..writeln('  const ${model.name}AnyOf(this.matches, this.rawValue);')
        ..writeln()
        ..writeln('  final List<${model.name}> matches;')
        ..writeln('  final Object? rawValue;')
        ..writeln()
        ..writeln('  @override')
        ..writeln('  Object? toJson() => $helperName(rawValue);')
        ..writeln('}')
        ..writeln();
    }

    buffer
      ..writeln('Object? $helperName(Object? value) {')
      ..writeln('  if (value == null || value is String ||')
      ..writeln('      value is num || value is bool) {')
      ..writeln('    return value;')
      ..writeln('  }')
      ..writeln('  if (value is DateTime) {')
      ..writeln('    return value.toIso8601String();')
      ..writeln('  }')
      ..writeln('  if (value is Iterable) {')
      ..writeln('    return value.map($helperName).toList(growable: false);')
      ..writeln('  }')
      ..writeln('  if (value is Map) {')
      ..writeln('    return value.map(')
      ..writeln(
        '      (key, item) => MapEntry('
        'key.toString(), $helperName(item)),',
      )
      ..writeln('    );')
      ..writeln('  }')
      ..writeln('  return (value as dynamic).toJson();')
      ..writeln('}');
    return '${buffer.toString().trimRight()}\n';
  }

  String _unionCasePredicate(UnionCase unionCase, String value) {
    if (unionCase.allowedValues.isNotEmpty) {
      final values = unionCase.allowedValues.map(_dartLiteral).join(', ');
      return '<Object?>{$values}.contains($value)';
    }
    return switch (unionCase.matchKind) {
      UnionMatchKind.string => '$value is String',
      UnionMatchKind.integer => '$value is int',
      UnionMatchKind.number => '$value is num',
      UnionMatchKind.boolean => '$value is bool',
      UnionMatchKind.array => '$value is List',
      UnionMatchKind.nullValue => '$value == null',
      UnionMatchKind.any => 'true',
      UnionMatchKind.object =>
        '$value is Map'
            '${unionCase.requiredProperties.map((property) => " && $value.containsKey(${_dartLiteral(property)})").join()}',
    };
  }

  String _unionDecodeExpression(DartType type, String value) {
    if (type.kind == TypeKind.list) {
      final itemType = type.arguments.first;
      return '($value as List)'
          '.map((item) => ${_unionDecodeExpression(itemType, 'item')})'
          '.toList(growable: false)';
    }
    if (type.kind == TypeKind.map) {
      final valueType = type.arguments.last;
      return 'Map<String, dynamic>.from($value as Map)'
          '.map((key, item) => MapEntry('
          'key, ${_unionDecodeExpression(valueType, 'item')}))';
    }
    if (type.kind == TypeKind.dynamicType || type.kind == TypeKind.objectType) {
      return value;
    }
    if (type.kind == TypeKind.voidType) {
      return 'null';
    }

    final name = type.name;
    switch (name) {
      case 'Null':
        return 'null';
      case 'String':
        return '$value as String';
      case 'int':
        return '($value as num).toInt()';
      case 'double':
        return '($value as num).toDouble()';
      case 'num':
        return '$value as num';
      case 'bool':
        return '$value as bool';
      case 'DateTime':
        return 'DateTime.parse($value as String)';
    }
    final model = _modelIndex[name];
    if (model?.kind == ModelKind.enumType) {
      final fallback = model!.enumValues
          .where((enumValue) => enumValue.isFallback)
          .firstOrNull;
      final orElse = fallback == null
          ? ''
          : ', orElse: () => $name.${fallback.name}';
      return '$name.values.firstWhere('
          '(item) => item.toJson() == $value$orElse)';
    }
    return '$name.fromJson(Map<String, dynamic>.from($value as Map))';
  }

  String _renderEnumFile(ModelSpec model) {
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln()
      ..writeln("import 'package:json_annotation/json_annotation.dart';")
      ..writeln();

    if (model.description != null && model.description!.trim().isNotEmpty) {
      for (final line in _docComment(model.description!)) {
        buffer.writeln(line);
      }
    }

    buffer.writeln('enum ${model.name} {');
    for (final value in model.enumValues) {
      if (value.description != null && value.description!.trim().isNotEmpty) {
        for (final line in _docComment(value.description!, prefix: '  ')) {
          buffer.writeln(line);
        }
      }
      buffer.writeln('  @JsonValue(${_dartLiteral(value.rawValue)})');
      buffer.writeln('  ${value.name},');
    }
    buffer
      ..writeln('  ;')
      ..writeln()
      ..writeln('  Object toJson() => switch (this) {');
    for (final value in model.enumValues) {
      buffer.writeln(
        '    ${model.name}.${value.name} => ${_dartLiteral(value.rawValue)},',
      );
    }
    buffer
      ..writeln('  };')
      ..writeln('}');
    return buffer.toString();
  }

  String _renderApiFile({
    required List<ApiOperation> operations,
    required String version,
    required String className,
    required String fileName,
    required String? defaultBaseUrl,
  }) {
    final currentDir = p.join(config.output.apiDir, version);
    final useTransportAdapter = operations.any(
      _operationRequiresTransportAdapter,
    );
    final modelsIndexPath = p
        .relative(
          p.join(config.output.modelsDir, 'api_models.dart'),
          from: currentDir,
        )
        .replaceAll('\\', '/');

    final imports = <String>[
      if (useTransportAdapter) "import 'dart:convert';",
      if (operations.any(
        (operation) => _operationUsesNamedType(operation, 'File'),
      ))
        "import 'dart:io';",
      if (operations.any(
        (operation) => _operationUsesNamedType(operation, 'Uint8List'),
      ))
        "import 'dart:typed_data';",
      "import 'package:dio/dio.dart' hide Headers;",
      "import 'package:retrofit/retrofit.dart';",
      "import '$modelsIndexPath';",
    ];
    final externalApiImports = <String>{};
    _addExternalTypeImports(
      externalApiImports,
      operations.expand(_operationDartTypes),
    );
    imports.addAll(externalApiImports);

    final wrapperImport = config.generation.api.responseWrapper.externalImport;
    if (config.generation.api.responseWrapper.mode ==
            ResponseWrapperMode.externalGeneric &&
        wrapperImport != null &&
        wrapperImport.isNotEmpty) {
      imports.add("import '$wrapperImport';");
    }

    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln('// ignore_for_file: type=lint, unused_element, unused_import')
      ..writeln();
    final sortedImports = imports.toList()..sort();
    for (final import in sortedImports) {
      buffer.writeln(import);
    }

    final partStem = p.basenameWithoutExtension(fileName);
    final retrofitClassName = useTransportAdapter
        ? '_${className}Retrofit'
        : className;
    buffer
      ..writeln()
      ..writeln("part '$partStem.g.dart';");

    if (useTransportAdapter) {
      buffer
        ..writeln()
        ..write(
          _renderTransportAdapterClass(
            operations: operations,
            className: className,
            retrofitClassName: retrofitClassName,
          ),
        )
        ..writeln();
    }

    final restApiArguments = <String>[
      if (defaultBaseUrl != null)
        "baseUrl: '${escapeDartString(defaultBaseUrl)}'",
      'parser: Parser.JsonSerializable',
    ];
    buffer
      ..writeln()
      ..writeln('@RestApi(${restApiArguments.join(', ')})')
      ..writeln('abstract class $retrofitClassName {')
      ..writeln(
        '  factory $retrofitClassName(Dio dio, {String? baseUrl}) = '
        '_$retrofitClassName;',
      )
      ..writeln();

    for (final operation in operations) {
      if (!useTransportAdapter) {
        _writeOperationDocumentation(buffer, operation);
      }
      _writeOperationWireAnnotations(buffer, operation);
      final baseOperationPath =
          operation.serverUrl != null && operation.serverUrl != defaultBaseUrl
          ? _joinServerAndOperationPath(operation.serverUrl!, operation.path)
          : operation.path;
      final operationPath =
          useTransportAdapter &&
              operation.parameters.any((parameter) => parameter.allowReserved)
          ? '$baseOperationPath{reservedQuery}'
          : baseOperationPath;
      buffer
        ..writeln(
          "  @${operation.method}('${escapeDartString(operationPath)}')",
        )
        ..writeln(
          '  Future<${operation.returnType.render()}> '
          '${operation.methodName}('
          '${useTransportAdapter ? _renderRawApiParameters(operation) : _renderApiParameters(operation)});',
        )
        ..writeln();
    }

    buffer.writeln('}');
    if (useTransportAdapter) {
      buffer
        ..writeln()
        ..write(_renderTransportSerializationHelpers());
    }
    return buffer.toString();
  }

  void _writeOperationDocumentation(
    StringBuffer buffer,
    ApiOperation operation,
  ) {
    if (operation.summary != null && operation.summary!.trim().isNotEmpty) {
      for (final line in _docComment(operation.summary!)) {
        buffer.writeln('  $line');
      }
    }
    if (operation.description != null &&
        operation.description!.trim().isNotEmpty &&
        operation.description != operation.summary) {
      for (final line in _docComment(operation.description!)) {
        buffer.writeln('  $line');
      }
    }
    for (final response in operation.responses) {
      final content = response.contentType == null
          ? ''
          : ' ${response.contentType}';
      final body = response.hasBody ? ' ${response.bodyType.render()}' : '';
      buffer.writeln(
        '  /// Response ${response.statusCode}:$content$body'
        '${response.description == null ? '' : ' — ${response.description}'}',
      );
      for (final header in response.headers) {
        buffer.writeln(
          '  ///   Header ${header.name}: ${header.type.render()}'
          '${header.description == null ? '' : ' — ${header.description}'}',
        );
      }
    }
    if (operation.security.isNotEmpty) {
      final alternatives = operation.security
          .map((requirement) {
            if (requirement.allowsAnonymous) {
              return 'anonymous';
            }
            return requirement.schemes.entries
                .map(
                  (entry) => entry.value.isEmpty
                      ? entry.key
                      : '${entry.key}(${entry.value.join(', ')})',
                )
                .join(' + ');
          })
          .join(' OR ');
      buffer.writeln('  /// Security: $alternatives');
    }
    if (operation.deprecated) {
      buffer.writeln("  @Deprecated('Deprecated in OpenAPI spec.')");
    }
  }

  void _writeOperationWireAnnotations(
    StringBuffer buffer,
    ApiOperation operation,
  ) {
    final headers = <String, String>{};
    final requestBody = operation.requestBody;
    if (requestBody != null &&
        requestBody.contentType != null &&
        requestBody.kind != ApiRequestBodyKind.multipart &&
        requestBody.kind != ApiRequestBodyKind.formUrlEncoded) {
      headers['Content-Type'] = requestBody.contentType!;
    }
    final primaryResponse = operation.primarySuccessResponse;
    if (primaryResponse?.contentType != null) {
      headers['Accept'] = primaryResponse!.contentType!;
    }
    if (headers.isNotEmpty) {
      final values = headers.entries
          .map(
            (entry) =>
                '${_dartLiteral(entry.key)}: ${_dartLiteral(entry.value)}',
          )
          .join(', ');
      buffer.writeln('  @Headers(<String, dynamic>{$values})');
    }

    switch (primaryResponse?.bodyKind) {
      case ApiResponseBodyKind.bytes:
        buffer.writeln('  @DioResponseType(ResponseType.bytes)');
        break;
      case ApiResponseBodyKind.stream:
        buffer.writeln('  @DioResponseType(ResponseType.stream)');
        break;
      case ApiResponseBodyKind.text:
        buffer.writeln('  @DioResponseType(ResponseType.plain)');
        break;
      case ApiResponseBodyKind.none:
      case ApiResponseBodyKind.json:
      case ApiResponseBodyKind.other:
      case null:
        break;
    }

    switch (requestBody?.kind) {
      case ApiRequestBodyKind.multipart:
        buffer.writeln('  @MultiPart()');
        break;
      case ApiRequestBodyKind.formUrlEncoded:
        buffer.writeln('  @FormUrlEncoded()');
        break;
      case ApiRequestBodyKind.json:
      case ApiRequestBodyKind.binary:
      case null:
        break;
    }
  }

  bool _operationRequiresTransportAdapter(ApiOperation operation) {
    if (operation.requestBody?.kind == ApiRequestBodyKind.formUrlEncoded) {
      return true;
    }
    return operation.parameters.any(_parameterRequiresSerialization);
  }

  bool _parameterRequiresSerialization(ApiParameter parameter) {
    if (parameter.allowReserved ||
        parameter.location == 'cookie' ||
        parameter.contentType != null) {
      return true;
    }
    final isStructured =
        parameter.type.isCollection || _isObjectParameterType(parameter.type);
    final isEnum = _isEnumParameterType(parameter.type);

    return switch (parameter.location) {
      'path' => parameter.style != ApiParameterStyle.simple || isStructured,
      'header' => isStructured || isEnum,
      'query' =>
        parameter.style == ApiParameterStyle.spaceDelimited ||
            parameter.style == ApiParameterStyle.pipeDelimited ||
            (parameter.style == ApiParameterStyle.form &&
                !parameter.explode &&
                isStructured),
      _ => false,
    };
  }

  String _renderTransportAdapterClass({
    required List<ApiOperation> operations,
    required String className,
    required String retrofitClassName,
  }) {
    final buffer = StringBuffer()
      ..writeln('class $className {')
      ..writeln(
        '  $className(Dio dio, {String? baseUrl}) '
        ': _delegate = $retrofitClassName(dio, baseUrl: baseUrl);',
      )
      ..writeln()
      ..writeln('  final $retrofitClassName _delegate;')
      ..writeln();

    for (final operation in operations) {
      _writeOperationDocumentation(buffer, operation);
      buffer
        ..writeln(
          '  Future<${operation.returnType.render()}> '
          '${operation.methodName}(${_renderPublicApiParameters(operation)}) {',
        )
        ..writeln('    return _delegate.${operation.methodName}(');
      for (final argument in _renderAdapterInvocationArguments(operation)) {
        buffer.writeln('      $argument,');
      }
      buffer
        ..writeln('    );')
        ..writeln('  }')
        ..writeln();
    }

    buffer.writeln('}');
    return buffer.toString();
  }

  String _renderPublicApiParameters(ApiOperation operation) {
    final parameters = <String>[];
    for (final parameter in operation.parameters) {
      final defaultValue = _defaultExpressionForType(
        parameter.defaultValue,
        parameter.type,
      );
      final requiredPrefix = parameter.required ? 'required ' : '';
      final defaultSuffix = defaultValue == null ? '' : ' = $defaultValue';
      parameters.add(
        '$requiredPrefix${parameter.type.render()} '
        '${parameter.name}$defaultSuffix',
      );
    }

    _addPublicRequestBodyParameters(parameters, operation.requestBody);
    if (config.generation.api.cancelTokenSupport) {
      parameters.add('CancelToken? cancelToken');
    }
    return _renderNamedParameterList(parameters);
  }

  void _addPublicRequestBodyParameters(
    List<String> parameters,
    ApiRequestBody? requestBody,
  ) {
    if (requestBody == null) {
      return;
    }
    switch (requestBody.kind) {
      case ApiRequestBodyKind.multipart:
        for (final field in requestBody.multipartFields) {
          parameters.add(_plainBodyFieldParameter(field));
        }
        break;
      case ApiRequestBodyKind.formUrlEncoded:
        for (final field in requestBody.formFields) {
          parameters.add(_plainBodyFieldParameter(field));
        }
        break;
      case ApiRequestBodyKind.json:
      case ApiRequestBodyKind.binary:
        final requiredPrefix = requestBody.required ? 'required ' : '';
        parameters.add(
          '$requiredPrefix${requestBody.type?.render() ?? 'Object?'} '
          '${requestBody.parameterName}',
        );
        break;
    }
  }

  String _plainBodyFieldParameter(ApiMultipartField field) {
    final requiredPrefix = field.required ? 'required ' : '';
    return '$requiredPrefix${field.type.render()} ${field.name}';
  }

  List<String> _renderAdapterInvocationArguments(ApiOperation operation) {
    final arguments = <String>[];
    final cookieParameters = <ApiParameter>[];
    final reservedParameters = <ApiParameter>[];

    for (final parameter in operation.parameters) {
      if (parameter.location == 'cookie') {
        cookieParameters.add(parameter);
        continue;
      }
      if (parameter.allowReserved) {
        reservedParameters.add(parameter);
        continue;
      }

      var expression = parameter.name;
      if (_parameterRequiresSerialization(parameter)) {
        if (parameter.contentType != null) {
          expression =
              '_serializeOpenApiContentParameter('
              '${parameter.name}, ${_dartLiteral(parameter.contentType)})';
        } else {
          expression =
              '_serializeOpenApiParameter('
              'name: ${_dartLiteral(parameter.wireName)}, '
              'value: ${parameter.name}, '
              'location: ${_dartLiteral(parameter.location)}, '
              'style: ${_dartLiteral(parameter.style.name)}, '
              'explode: ${parameter.explode})';
        }
        if (parameter.required) {
          expression = '$expression!';
        }
      }
      arguments.add('${parameter.name}: $expression');
    }

    if (cookieParameters.isNotEmpty) {
      final records = cookieParameters
          .map(
            (parameter) =>
                '(name: ${_dartLiteral(parameter.wireName)}, '
                'value: ${parameter.name}, explode: ${parameter.explode})',
          )
          .join(', ');
      arguments.add(
        'cookieHeader: _openApiCookieHeader('
        '<({String name, Object? value, bool explode})>[$records])',
      );
    }

    if (reservedParameters.isNotEmpty) {
      final records = reservedParameters
          .map(
            (parameter) =>
                '(name: ${_dartLiteral(parameter.wireName)}, '
                'value: ${parameter.name}, '
                'style: ${_dartLiteral(parameter.style.name)}, '
                'explode: ${parameter.explode})',
          )
          .join(', ');
      arguments.add(
        'reservedQuery: _openApiReservedQuery('
        '<({String name, Object? value, String style, bool explode})>'
        '[$records])',
      );
    }

    final requestBody = operation.requestBody;
    if (requestBody != null) {
      switch (requestBody.kind) {
        case ApiRequestBodyKind.multipart:
          for (final field in requestBody.multipartFields) {
            arguments.add('${field.name}: ${field.name}');
          }
          break;
        case ApiRequestBodyKind.formUrlEncoded:
          for (final field in requestBody.formFields) {
            arguments.add('${field.name}: _openApiJsonValue(${field.name})');
          }
          break;
        case ApiRequestBodyKind.json:
        case ApiRequestBodyKind.binary:
          arguments.add(
            '${requestBody.parameterName}: ${requestBody.parameterName}',
          );
          break;
      }
    }
    if (config.generation.api.cancelTokenSupport) {
      arguments.add('cancelToken: cancelToken');
    }
    return arguments;
  }

  String _renderRawApiParameters(ApiOperation operation) {
    final parameters = <String>[];
    final cookieParameters = operation.parameters
        .where((parameter) => parameter.location == 'cookie')
        .toList(growable: false);
    final hasReservedParameter = operation.parameters.any(
      (parameter) => parameter.allowReserved,
    );

    for (final parameter in operation.parameters) {
      if (parameter.location == 'cookie' || parameter.allowReserved) {
        continue;
      }
      final annotation = _rawParameterAnnotation(parameter);
      final type = _parameterRequiresSerialization(parameter)
          ? (parameter.required ? 'String' : 'String?')
          : parameter.type.render();
      parameters.add('$annotation required $type ${parameter.name}');
    }

    if (cookieParameters.isNotEmpty) {
      parameters.add("@Header('Cookie') required String? cookieHeader");
    }
    if (hasReservedParameter) {
      parameters.add("@Path('reservedQuery') required String reservedQuery");
    }

    final requestBody = operation.requestBody;
    if (requestBody != null) {
      switch (requestBody.kind) {
        case ApiRequestBodyKind.multipart:
          for (final field in requestBody.multipartFields) {
            parameters.add(
              '${_multipartAnnotation(field)} required '
              '${field.type.render()} ${field.name}',
            );
          }
          break;
        case ApiRequestBodyKind.formUrlEncoded:
          for (final field in requestBody.formFields) {
            parameters.add(
              "@Field('${escapeDartString(field.wireName)}') "
              'required Object? ${field.name}',
            );
          }
          break;
        case ApiRequestBodyKind.json:
        case ApiRequestBodyKind.binary:
          final bodyAnnotation = requestBody.required
              ? '@Body()'
              : '@Body(nullToAbsent: true)';
          parameters.add(
            '$bodyAnnotation required '
            '${requestBody.type?.render() ?? 'Object?'} '
            '${requestBody.parameterName}',
          );
          break;
      }
    }
    if (config.generation.api.cancelTokenSupport) {
      parameters.add('@CancelRequest() required CancelToken? cancelToken');
    }
    return _renderNamedParameterList(parameters);
  }

  String _rawParameterAnnotation(ApiParameter parameter) {
    return switch (parameter.location) {
      'path' => "@Path('${escapeDartString(parameter.wireName)}')",
      'header' => "@Header('${escapeDartString(parameter.wireName)}')",
      'query'
          when parameter.style == ApiParameterStyle.form &&
              parameter.explode &&
              _isObjectParameterType(parameter.type) =>
        '@Queries()',
      _ => "@Query('${escapeDartString(parameter.wireName)}')",
    };
  }

  String _renderNamedParameterList(List<String> parameters) {
    if (parameters.isEmpty) {
      return '';
    }
    final buffer = StringBuffer()..writeln('{');
    for (final parameter in parameters) {
      buffer.writeln('    $parameter,');
    }
    buffer.write('  }');
    return buffer.toString();
  }

  String _renderApiParameters(ApiOperation operation) {
    final parameters = <String>[];
    for (final parameter in operation.parameters) {
      final annotation = switch (parameter.location) {
        'path' => "@Path('${escapeDartString(parameter.wireName)}')",
        'header' => "@Header('${escapeDartString(parameter.wireName)}')",
        'cookie' => "@Header('Cookie')",
        'query'
            when parameter.style == ApiParameterStyle.form &&
                parameter.explode &&
                _isObjectParameterType(parameter.type) =>
          '@Queries()',
        _ =>
          "@Query('${escapeDartString(parameter.wireName)}'"
              "${parameter.allowReserved ? ', encoded: true' : ''})",
      };
      final defaultValue = _defaultExpressionForType(
        parameter.defaultValue,
        parameter.type,
      );
      final requiredPrefix = parameter.required ? 'required ' : '';
      final defaultSuffix = defaultValue == null ? '' : ' = $defaultValue';
      parameters.add(
        '$annotation $requiredPrefix${parameter.type.render()} ${parameter.name}$defaultSuffix',
      );
    }

    final requestBody = operation.requestBody;
    if (requestBody != null) {
      switch (requestBody.kind) {
        case ApiRequestBodyKind.multipart:
          for (final field in requestBody.multipartFields) {
            parameters.add(_renderMultipartParameter(field));
          }
          break;
        case ApiRequestBodyKind.formUrlEncoded:
          for (final field in requestBody.formFields) {
            parameters.add(_renderFormParameter(field));
          }
          break;
        case ApiRequestBodyKind.json:
        case ApiRequestBodyKind.binary:
          final requiredPrefix = requestBody.required ? 'required ' : '';
          final bodyType = requestBody.type?.render() ?? 'Object';
          final bodyAnnotation = requestBody.required
              ? '@Body()'
              : '@Body(nullToAbsent: true)';
          parameters.add(
            '$bodyAnnotation $requiredPrefix$bodyType '
            '${requestBody.parameterName}',
          );
          break;
      }
    }

    if (config.generation.api.cancelTokenSupport) {
      parameters.add('@CancelRequest() CancelToken? cancelToken');
    }

    if (parameters.isEmpty) {
      return '';
    }

    final buffer = StringBuffer()..writeln('{');
    for (final parameter in parameters) {
      buffer.writeln('    $parameter,');
    }
    buffer.write('  }');
    return buffer.toString();
  }

  String _renderMultipartParameter(ApiMultipartField field) {
    final annotation = _multipartAnnotation(field);
    final requiredPrefix = field.required ? 'required ' : '';
    return '$annotation $requiredPrefix${field.type.render()} ${field.name}';
  }

  String _multipartAnnotation(ApiMultipartField field) {
    final contentType = field.contentType;
    return contentType == null
        ? "@Part(name: '${escapeDartString(field.wireName)}')"
        : "@Part(name: '${escapeDartString(field.wireName)}', "
              "contentType: '${escapeDartString(contentType)}')";
  }

  String _renderFormParameter(ApiMultipartField field) {
    final annotation = "@Field('${escapeDartString(field.wireName)}')";
    final requiredPrefix = field.required ? 'required ' : '';
    return '$annotation $requiredPrefix${field.type.render()} ${field.name}';
  }

  Iterable<DartType> _operationDartTypes(ApiOperation operation) sync* {
    yield operation.returnType;
    for (final parameter in operation.parameters) {
      yield parameter.type;
    }
    final requestBody = operation.requestBody;
    if (requestBody?.type != null) {
      yield requestBody!.type!;
    }
    for (final field
        in requestBody?.multipartFields ?? const <ApiMultipartField>[]) {
      yield field.type;
    }
    for (final field
        in requestBody?.formFields ?? const <ApiMultipartField>[]) {
      yield field.type;
    }
  }

  void _addExternalTypeImports(Set<String> imports, Iterable<DartType> types) {
    final names = <String>{};
    for (final type in types) {
      names.addAll(type.collectNamedNames());
    }
    for (final name in names) {
      final import = _externalImportForTypeName(name);
      if (import != null && import.isNotEmpty) {
        imports.add("import '${escapeDartString(import)}';");
      }
    }
  }

  String? _externalImportForTypeName(String typeName) {
    final explicit = config.generation.mappings.imports[typeName];
    if (explicit != null) {
      return explicit;
    }
    final mappings = <DartTypeMapping>[
      ...config.generation.mappings.schemas.values,
      ...config.generation.mappings.types.values,
    ];
    final typePattern = RegExp(
      '(^|[^A-Za-z0-9_])${RegExp.escape(typeName)}([^A-Za-z0-9_]|'
      r'$)',
    );
    for (final mapping in mappings) {
      if (mapping.import != null && typePattern.hasMatch(mapping.dartType)) {
        return mapping.import;
      }
    }
    return null;
  }

  bool _operationUsesNamedType(ApiOperation operation, String typeName) {
    if (_typeUsesNamed(operation.returnType, typeName)) {
      return true;
    }
    for (final parameter in operation.parameters) {
      if (_typeUsesNamed(parameter.type, typeName)) {
        return true;
      }
    }

    final requestBody = operation.requestBody;
    if (requestBody == null) {
      return false;
    }

    final bodyType = requestBody.type;
    if (bodyType != null && _typeUsesNamed(bodyType, typeName)) {
      return true;
    }

    for (final field in requestBody.multipartFields) {
      if (_typeUsesNamed(field.type, typeName)) {
        return true;
      }
    }
    for (final field in requestBody.formFields) {
      if (_typeUsesNamed(field.type, typeName)) {
        return true;
      }
    }

    return false;
  }

  bool _isObjectParameterType(DartType type) {
    if (type.kind == TypeKind.map || type.kind == TypeKind.objectType) {
      return true;
    }
    if (type.kind != TypeKind.named) {
      return false;
    }
    final model = _modelIndex[type.name];
    return model != null && model.kind == ModelKind.object;
  }

  bool _isEnumParameterType(DartType type) {
    if (type.kind != TypeKind.named) {
      return false;
    }
    return _modelIndex[type.name]?.kind == ModelKind.enumType;
  }

  String _renderTransportSerializationHelpers() {
    return r'''
Object? _openApiJsonValue(Object? value) {
  if (value == null ||
      value is String ||
      value is num ||
      value is bool) {
    return value;
  }
  if (value is DateTime) {
    return value.toIso8601String();
  }
  if (value is Iterable) {
    return value.map(_openApiJsonValue).toList(growable: false);
  }
  if (value is Map) {
    return value.map(
      (key, item) => MapEntry(key.toString(), _openApiJsonValue(item)),
    );
  }
  try {
    return (value as dynamic).toJson() as Object?;
  } on NoSuchMethodError {
    return value.toString();
  }
}

String _openApiScalar(Object? value) {
  final encoded = _openApiJsonValue(value);
  if (encoded == null) {
    return '';
  }
  if (encoded is Map || encoded is Iterable) {
    throw ArgumentError.value(value, 'value', 'Expected a scalar parameter.');
  }
  return encoded.toString();
}

String? _serializeOpenApiContentParameter(
  Object? value,
  String contentType,
) {
  if (value == null) {
    return null;
  }
  final mediaType = contentType.split(';').first.trim().toLowerCase();
  if (mediaType == 'application/json' || mediaType.endsWith('+json')) {
    return jsonEncode(_openApiJsonValue(value));
  }
  if (mediaType.startsWith('text/')) {
    return _openApiScalar(value);
  }
  throw ArgumentError.value(
    contentType,
    'contentType',
    'Unsupported OpenAPI parameter content type.',
  );
}

String? _serializeOpenApiParameter({
  required String name,
  required Object? value,
  required String location,
  required String style,
  required bool explode,
}) {
  if (value == null) {
    return null;
  }
  final encoded = _openApiJsonValue(value);
  final list = encoded is Iterable
      ? encoded.map(_openApiScalar).toList(growable: false)
      : null;
  final map = encoded is Map
      ? encoded.map(
          (key, item) => MapEntry(key.toString(), _openApiScalar(item)),
        )
      : null;
  final scalar = list == null && map == null ? _openApiScalar(encoded) : null;

  if (location == 'path') {
    switch (style) {
      case 'matrix':
        if (list != null) {
          return explode
              ? list.map((item) => ';$name=$item').join()
              : ';$name=${list.join(',')}';
        }
        if (map != null) {
          return explode
              ? map.entries
                  .map((entry) => ';${entry.key}=${entry.value}')
                  .join()
              : ';$name=${map.entries.expand(
                  (entry) => <String>[entry.key, entry.value],
                ).join(',')}';
        }
        return ';$name=$scalar';
      case 'label':
        if (list != null) {
          return '.${list.join(explode ? '.' : ',')}';
        }
        if (map != null) {
          final values = explode
              ? map.entries.map((entry) => '${entry.key}=${entry.value}')
              : map.entries.expand(
                  (entry) => <String>[entry.key, entry.value],
                );
          return '.${values.join(explode ? '.' : ',')}';
        }
        return '.$scalar';
      case 'simple':
        if (list != null) {
          return list.join(',');
        }
        if (map != null) {
          return explode
              ? map.entries
                  .map((entry) => '${entry.key}=${entry.value}')
                  .join(',')
              : map.entries.expand(
                  (entry) => <String>[entry.key, entry.value],
                ).join(',');
        }
        return scalar;
    }
  }

  if (location == 'header') {
    if (list != null) {
      return list.join(',');
    }
    if (map != null) {
      return explode
          ? map.entries
              .map((entry) => '${entry.key}=${entry.value}')
              .join(',')
          : map.entries.expand(
              (entry) => <String>[entry.key, entry.value],
            ).join(',');
    }
    return scalar;
  }

  if (location == 'query') {
    if (list != null) {
      return list.join(
        switch (style) {
          'spaceDelimited' => ' ',
          'pipeDelimited' => '|',
          _ => ',',
        },
      );
    }
    if (map != null) {
      return map.entries.expand(
        (entry) => <String>[entry.key, entry.value],
      ).join(',');
    }
    return scalar;
  }

  throw ArgumentError.value(location, 'location', 'Unsupported location.');
}

String? _openApiCookieHeader(
  List<({String name, Object? value, bool explode})> parameters,
) {
  final cookies = <String>[];
  for (final parameter in parameters) {
    if (parameter.value == null) {
      continue;
    }
    final encoded = _openApiJsonValue(parameter.value);
    if (encoded is Iterable) {
      final values = encoded
          .map(_openApiScalar)
          .map(Uri.encodeQueryComponent)
          .toList(growable: false);
      cookies.add(
        parameter.explode
            ? values
                .map(
                  (value) =>
                      '${Uri.encodeQueryComponent(parameter.name)}=$value',
                )
                .join('&')
            : '${Uri.encodeQueryComponent(parameter.name)}=${values.join(',')}',
      );
      continue;
    }
    if (encoded is Map) {
      final values = encoded.entries
          .map(
            (entry) => MapEntry(
              Uri.encodeQueryComponent(entry.key.toString()),
              Uri.encodeQueryComponent(_openApiScalar(entry.value)),
            ),
          )
          .toList(growable: false);
      cookies.add(
        parameter.explode
            ? values.map((entry) => '${entry.key}=${entry.value}').join('&')
            : '${Uri.encodeQueryComponent(parameter.name)}=${values.expand(
                (entry) => <String>[entry.key, entry.value],
              ).join(',')}',
      );
      continue;
    }
    cookies.add(
      '${Uri.encodeQueryComponent(parameter.name)}='
      '${Uri.encodeQueryComponent(_openApiScalar(encoded))}',
    );
  }
  return cookies.isEmpty ? null : cookies.join('; ');
}

String _openApiReservedQuery(
  List<({String name, Object? value, String style, bool explode})> parameters,
) {
  final pairs = <String>[];
  for (final parameter in parameters) {
    if (parameter.value == null) {
      continue;
    }
    final name = Uri.encodeQueryComponent(parameter.name);
    final encoded = _openApiJsonValue(parameter.value);
    if (encoded is Iterable) {
      final values = encoded
          .map(_openApiScalar)
          .map(_openApiAllowReserved)
          .toList(growable: false);
      if (parameter.explode && parameter.style == 'form') {
        pairs.addAll(values.map((value) => '$name=$value'));
      } else {
        final separator = switch (parameter.style) {
          'spaceDelimited' => '%20',
          'pipeDelimited' => '|',
          _ => ',',
        };
        pairs.add('$name=${values.join(separator)}');
      }
      continue;
    }
    if (encoded is Map) {
      final entries = encoded.entries
          .map(
            (entry) => MapEntry(
              Uri.encodeQueryComponent(entry.key.toString()),
              _openApiAllowReserved(_openApiScalar(entry.value)),
            ),
          )
          .toList(growable: false);
      if (parameter.style == 'deepObject') {
        pairs.addAll(
          entries.map(
            (entry) => '$name[${entry.key}]=${entry.value}',
          ),
        );
      } else if (parameter.explode) {
        pairs.addAll(entries.map((entry) => '${entry.key}=${entry.value}'));
      } else {
        pairs.add(
          '$name=${entries.expand(
            (entry) => <String>[entry.key, entry.value],
          ).join(',')}',
        );
      }
      continue;
    }
    pairs.add('$name=${_openApiAllowReserved(_openApiScalar(encoded))}');
  }
  return pairs.isEmpty ? '' : '?${pairs.join('&')}';
}

String _openApiAllowReserved(String value) {
  var encoded = Uri.encodeQueryComponent(value);
  const reserved = <String, String>{
    '%3A': ':',
    '%2F': '/',
    '%3F': '?',
    '%23': '#',
    '%5B': '[',
    '%5D': ']',
    '%40': '@',
    '%21': '!',
    '%24': r'$',
    '%26': '&',
    '%27': "'",
    '%28': '(',
    '%29': ')',
    '%2A': '*',
    '%2B': '+',
    '%2C': ',',
    '%3B': ';',
    '%3D': '=',
  };
  for (final entry in reserved.entries) {
    encoded = encoded.replaceAll(entry.key, entry.value);
  }
  return encoded;
}
''';
  }

  bool _typeUsesNamed(DartType type, String typeName) {
    if (type.kind == TypeKind.named && type.name == typeName) {
      return true;
    }
    for (final argument in type.arguments) {
      if (_typeUsesNamed(argument, typeName)) {
        return true;
      }
    }
    return false;
  }

  ({ModelSpec model, EnumValue value})? _enumFallbackForType(DartType type) {
    if (type.kind == TypeKind.named) {
      final model = _modelIndex[type.name];
      if (model != null && model.kind == ModelKind.enumType) {
        for (final value in model.enumValues) {
          if (value.isFallback) {
            return (model: model, value: value);
          }
        }
      }
    }
    for (final argument in type.arguments) {
      final fallback = _enumFallbackForType(argument);
      if (fallback != null) {
        return fallback;
      }
    }
    return null;
  }

  String _renderClientFile({
    required List<String> versionImports,
    required List<String> clientFields,
    required String? defaultBaseUrl,
    required Map<String, ApiSecurityScheme> securitySchemes,
    required List<ApiOperation> operations,
  }) {
    final clientClassName = config.generation.api.client.className;
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln()
      ..writeln("import 'package:dio/dio.dart';")
      ..writeln();

    final sortedImports = versionImports.toList()..sort();
    for (final import in sortedImports) {
      buffer.writeln(import);
    }

    buffer
      ..writeln()
      ..writeln('class $clientClassName {');
    if (defaultBaseUrl == null) {
      buffer.writeln('  $clientClassName(this._dio, {this.baseUrl});');
    } else {
      buffer.writeln(
        '  $clientClassName(this._dio, {String? baseUrl}) '
        ": baseUrl = baseUrl ?? '${escapeDartString(defaultBaseUrl)}';",
      );
    }
    buffer
      ..writeln()
      ..writeln('  final Dio _dio;')
      ..writeln('  final String? baseUrl;')
      ..writeln();

    _writeSecurityMetadata(
      buffer,
      securitySchemes: securitySchemes,
      operations: operations,
    );

    final sortedFields = clientFields.toList()..sort();
    for (final field in sortedFields) {
      buffer.writeln(field);
    }

    buffer.writeln('}');
    return buffer.toString();
  }

  void _writeSecurityMetadata(
    StringBuffer buffer, {
    required Map<String, ApiSecurityScheme> securitySchemes,
    required List<ApiOperation> operations,
  }) {
    buffer.writeln(
      '  /// OpenAPI security schemes for Dio interceptors or calling code.',
    );
    buffer.writeln(
      '  static const securitySchemes = '
      '<String, Map<String, Object?>>{',
    );
    final schemeNames = securitySchemes.keys.toList()..sort();
    for (final name in schemeNames) {
      final scheme = securitySchemes[name]!;
      final values = <String, String>{
        'type': _dartLiteral(scheme.type.name),
        if (scheme.scheme != null) 'scheme': _dartLiteral(scheme.scheme),
        if (scheme.bearerFormat != null)
          'bearerFormat': _dartLiteral(scheme.bearerFormat),
        if (scheme.parameterName != null)
          'name': _dartLiteral(scheme.parameterName),
        if (scheme.location != null) 'in': _dartLiteral(scheme.location),
        if (scheme.openIdConnectUrl != null)
          'openIdConnectUrl': _dartLiteral(scheme.openIdConnectUrl),
        if (scheme.oauthScopes.isNotEmpty)
          'scopes':
              '<String>[${scheme.oauthScopes.map(_dartLiteral).join(', ')}]',
      };
      buffer.writeln(
        '    ${_dartLiteral(name)}: <String, Object?>{'
        '${values.entries.map((entry) => '${_dartLiteral(entry.key)}: ${entry.value}').join(', ')}'
        '},',
      );
    }
    buffer
      ..writeln('  };')
      ..writeln()
      ..writeln(
        '  /// Per-operation security: the outer list is OR; map entries are AND.',
      )
      ..writeln(
        '  static const operationSecurity = '
        '<String, List<Map<String, List<String>>>>{',
      );
    final sortedOperations = operations.toList()
      ..sort((left, right) => left.methodName.compareTo(right.methodName));
    for (final operation in sortedOperations) {
      final requirements = operation.security
          .map((requirement) {
            final schemes = requirement.schemes.entries.map(
              (entry) =>
                  '${_dartLiteral(entry.key)}: '
                  '<String>[${entry.value.map(_dartLiteral).join(', ')}]',
            );
            return '<String, List<String>>{${schemes.join(', ')}}';
          })
          .join(', ');
      buffer.writeln(
        '    ${_dartLiteral('${operation.method} ${operation.path}')}: '
        '<Map<String, List<String>>>[$requirements],',
      );
    }
    buffer
      ..writeln('  };')
      ..writeln();
  }

  String? _defaultExpressionFor(ModelField field) {
    final explicitDefault = _defaultExpressionForType(
      field.defaultValue,
      field.type,
    );
    if (explicitDefault != null) {
      return explicitDefault;
    }

    if (config.generation.models.defaultNonNullableListToEmpty &&
        field.required &&
        field.type.kind == TypeKind.list) {
      return '<${field.type.arguments.first.render()}>[]';
    }
    return null;
  }

  String? _defaultExpressionForType(Object? value, DartType type) {
    if (value == null) {
      return null;
    }

    if (type.kind == TypeKind.named) {
      final model = _modelIndex[type.name];
      if (model != null && model.kind == ModelKind.enumType) {
        for (final enumValue in model.enumValues) {
          if (enumValue.rawValue == value) {
            return '${type.name}.${enumValue.name}';
          }
        }
      }
    }

    return _dartLiteral(value);
  }

  String _dartLiteral(Object? value) {
    if (value == null) {
      return 'null';
    }
    if (value is String) {
      return "'${escapeDartString(value)}'";
    }
    if (value is bool || value is num) {
      return value.toString();
    }
    if (value is List) {
      final items = value.map(_dartLiteral).join(', ');
      return '[$items]';
    }
    if (value is Map) {
      final entries = value.entries
          .map(
            (entry) =>
                '${_dartLiteral(entry.key)}: ${_dartLiteral(entry.value)}',
          )
          .join(', ');
      return '{$entries}';
    }
    return "'${escapeDartString(value.toString())}'";
  }

  String _simpleLibraryFile(List<String> exports) {
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln()
      ..writeln('library;')
      ..writeln();
    for (final export in exports) {
      buffer.writeln(export);
    }
    return buffer.toString();
  }

  List<String> _docComment(String text, {String prefix = ''}) {
    return text
        .trim()
        .split('\n')
        .map((line) => '$prefix/// ${line.trim()}')
        .toList(growable: false);
  }

  String _renderConstraints(Map<String, Object?> constraints) {
    return constraints.entries
        .map(
          (entry) =>
              '${entry.key}=${entry.value.toString().replaceAll(RegExp(r'\s+'), ' ')}',
        )
        .join(', ');
  }

  String _modelCategoryDirectory(ModelCategory category) {
    return switch (category) {
      ModelCategory.request => 'request',
      ModelCategory.result => 'result',
      ModelCategory.shared => 'shared',
      ModelCategory.enums => 'enums',
    };
  }

  String _modelFileStem(ModelSpec model) {
    final prefix = config.generation.models.classPrefix;
    final trimmed = model.name.startsWith(prefix)
        ? model.name.substring(prefix.length)
        : model.name;
    final candidate = trimmed.isEmpty ? model.name : trimmed;
    return toSnakeCase(candidate);
  }

  String _joinServerAndOperationPath(String serverUrl, String operationPath) {
    final left = serverUrl.endsWith('/')
        ? serverUrl.substring(0, serverUrl.length - 1)
        : serverUrl;
    final right = operationPath.startsWith('/')
        ? operationPath
        : '/$operationPath';
    return '$left$right';
  }

  String _apiFileName(String groupKey, String version) {
    if (config.output.splitByTags) {
      return '${toSnakeCase(groupKey)}_api.dart';
    }
    return '${toSnakeCase(version)}_api.dart';
  }

  String _apiClassName(String groupKey, String version) {
    if (config.output.splitByTags) {
      return '${toPascalCase(groupKey)}Api';
    }
    final base = config.generation.api.client.className;
    return version == 'v1' ? '${base}Api' : '$base${toPascalCase(version)}Api';
  }

  String _clientPropertyName(String groupKey, String version) {
    final base = config.output.splitByTags
        ? toCamelCase(groupKey)
        : toCamelCase(version);
    return version == 'v1' || !config.output.splitByTags
        ? base
        : '$base${toPascalCase(version)}';
  }
}
