import 'package:path/path.dart' as p;

import '../config/config.dart';
import '../ir/ir.dart';
import '../util/utils.dart';

class DartGenerator {
  DartGenerator(this.config);

  final KoiSwaggerConfig config;
  late Map<String, ModelSpec> _modelIndex;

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
      files.addAll(_buildApiFiles(document.operations));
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

  List<GeneratedFile> _buildApiFiles(List<ApiOperation> operations) {
    if (!config.generation.api.useRetrofit) {
      throw UnsupportedError('当前版本只支持 Retrofit API 生成。');
    }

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
        return _renderObjectModelFile(
          model,
          relativePath: relativePath,
          modelFiles: modelFiles,
        );
    }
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

    final jsonSerializable = config.generation.models.jsonSerializable;
    final fieldLines = <String>[];
    for (final field in model.fields) {
      final description = field.description;
      if (description != null && description.trim().isNotEmpty) {
        fieldLines.addAll(_docComment(description, prefix: '    '));
      }

      final annotations = <String>[];
      if (field.name != field.wireName) {
        annotations.add(
          "@JsonKey(name: '${escapeDartString(field.wireName)}')",
        );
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
      ..writeln('}');

    return buffer.toString();
  }

  String _renderUnionFile(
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

    final discriminatorKey = model.discriminatorKey ?? 'type';
    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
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
      buffer.writeln('  @JsonValue(${_dartLiteral(value.rawValue)})');
      buffer.writeln('  ${value.name},');
    }
    buffer.writeln('}');
    return buffer.toString();
  }

  String _renderApiFile({
    required List<ApiOperation> operations,
    required String version,
    required String className,
    required String fileName,
  }) {
    final currentDir = p.join(config.output.apiDir, version);
    final modelsIndexPath = p
        .relative(
          p.join(config.output.modelsDir, 'api_models.dart'),
          from: currentDir,
        )
        .replaceAll('\\', '/');

    final imports = <String>[
      if (operations.any(
        (operation) => _operationUsesNamedType(operation, 'File'),
      ))
        "import 'dart:io';",
      if (operations.any(
        (operation) => _operationUsesNamedType(operation, 'Uint8List'),
      ))
        "import 'dart:typed_data';",
      "import 'package:dio/dio.dart';",
      "import 'package:retrofit/retrofit.dart';",
      "import '$modelsIndexPath';",
    ];

    final wrapperImport = config.generation.api.responseWrapper.externalImport;
    if (config.generation.api.responseWrapper.mode ==
            ResponseWrapperMode.externalGeneric &&
        wrapperImport != null &&
        wrapperImport.isNotEmpty) {
      imports.add("import '$wrapperImport';");
    }

    final buffer = StringBuffer()
      ..writeln('// GENERATED BY koi_swagger_parser. DO NOT EDIT BY HAND.')
      ..writeln();
    final sortedImports = imports.toList()..sort();
    for (final import in sortedImports) {
      buffer.writeln(import);
    }

    final partStem = p.basenameWithoutExtension(fileName);
    buffer
      ..writeln()
      ..writeln("part '$partStem.g.dart';")
      ..writeln()
      ..writeln('@RestApi(parser: Parser.JsonSerializable)')
      ..writeln('abstract class $className {')
      ..writeln(
        '  factory $className(Dio dio, {String? baseUrl}) = _$className;',
      )
      ..writeln();

    for (final operation in operations) {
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
      if (operation.deprecated) {
        buffer.writeln("  @Deprecated('Deprecated in OpenAPI spec.')");
      }
      if (operation.requestBody?.kind == ApiRequestBodyKind.multipart) {
        buffer.writeln('  @MultiPart()');
      }
      buffer
        ..writeln("  @${operation.method}('${operation.path}')")
        ..writeln(
          '  Future<${operation.returnType.render()}> '
          '${operation.methodName}(${_renderApiParameters(operation)});',
        )
        ..writeln();
    }

    buffer.writeln('}');
    return buffer.toString();
  }

  String _renderApiParameters(ApiOperation operation) {
    final parameters = <String>[];
    for (final parameter in operation.parameters) {
      final annotation = switch (parameter.location) {
        'path' => "@Path('${escapeDartString(parameter.wireName)}')",
        'header' => "@Header('${escapeDartString(parameter.wireName)}')",
        _ => "@Query('${escapeDartString(parameter.wireName)}')",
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
      if (requestBody.kind == ApiRequestBodyKind.multipart) {
        for (final field in requestBody.multipartFields) {
          parameters.add(_renderMultipartParameter(field));
        }
      } else {
        final requiredPrefix = requestBody.required ? 'required ' : '';
        final bodyType = requestBody.type?.render() ?? 'Object';
        parameters.add(
          '@Body() $requiredPrefix$bodyType ${requestBody.parameterName}',
        );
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
    final contentType = field.contentType;
    final annotation = contentType == null
        ? "@Part(name: '${escapeDartString(field.wireName)}')"
        : "@Part(name: '${escapeDartString(field.wireName)}', contentType: '${escapeDartString(contentType)}')";
    final requiredPrefix = field.required ? 'required ' : '';
    return '$annotation $requiredPrefix${field.type.render()} ${field.name}';
  }

  bool _operationUsesNamedType(ApiOperation operation, String typeName) {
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

    return false;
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

  String _renderClientFile({
    required List<String> versionImports,
    required List<String> clientFields,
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
      ..writeln('class $clientClassName {')
      ..writeln('  $clientClassName(this._dio, {this.baseUrl});')
      ..writeln()
      ..writeln('  final Dio _dio;')
      ..writeln('  final String? baseUrl;')
      ..writeln();

    final sortedFields = clientFields.toList()..sort();
    for (final field in sortedFields) {
      buffer.writeln(field);
    }

    buffer.writeln('}');
    return buffer.toString();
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
