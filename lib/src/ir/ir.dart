enum ModelKind { object, enumType, unionType }

enum ModelCategory { request, result, shared, enums }

enum UsageKind { request, result, shared }

enum TypeKind { named, list, map, dynamicType, objectType, voidType }

enum ApiRequestBodyKind { json, multipart }

class DartType {
  const DartType.named(
    this.name, {
    this.nullable = false,
    this.arguments = const <DartType>[],
  }) : kind = TypeKind.named;

  DartType.list(DartType itemType, {this.nullable = false})
    : kind = TypeKind.list,
      name = 'List',
      arguments = <DartType>[itemType];

  DartType.map(DartType valueType, {this.nullable = false})
    : kind = TypeKind.map,
      name = 'Map',
      arguments = <DartType>[const DartType.named('String'), valueType];

  const DartType.dynamicType({this.nullable = false})
    : kind = TypeKind.dynamicType,
      name = 'dynamic',
      arguments = const <DartType>[];

  const DartType.objectType({this.nullable = false})
    : kind = TypeKind.objectType,
      name = 'Object',
      arguments = const <DartType>[];

  const DartType.voidType()
    : kind = TypeKind.voidType,
      name = 'void',
      arguments = const <DartType>[],
      nullable = false;

  final TypeKind kind;
  final String name;
  final List<DartType> arguments;
  final bool nullable;

  DartType asNullable() {
    if (nullable || kind == TypeKind.voidType) {
      return this;
    }
    switch (kind) {
      case TypeKind.named:
        return DartType.named(name, nullable: true, arguments: arguments);
      case TypeKind.list:
        return DartType.list(arguments.first, nullable: true);
      case TypeKind.map:
        return DartType.map(arguments.last, nullable: true);
      case TypeKind.dynamicType:
        return const DartType.dynamicType(nullable: true);
      case TypeKind.objectType:
        return const DartType.objectType(nullable: true);
      case TypeKind.voidType:
        return this;
    }
  }

  bool get isCollection => kind == TypeKind.list || kind == TypeKind.map;

  String render() {
    final suffix = nullable ? '?' : '';
    return switch (kind) {
      TypeKind.named =>
        arguments.isEmpty
            ? '$name$suffix'
            : '$name<${arguments.map((item) => item.render()).join(', ')}>$suffix',
      TypeKind.list => 'List<${arguments.first.render()}>$suffix',
      TypeKind.map => 'Map<String, ${arguments.last.render()}>$suffix',
      TypeKind.dynamicType => 'dynamic',
      TypeKind.objectType => nullable ? 'Object?' : 'Object',
      TypeKind.voidType => 'void',
    };
  }

  Set<String> collectReferencedNames(Set<String> candidates) {
    final result = <String>{};
    if (kind == TypeKind.named && candidates.contains(name)) {
      result.add(name);
    }
    for (final argument in arguments) {
      result.addAll(argument.collectReferencedNames(candidates));
    }
    return result;
  }
}

class ModelField {
  const ModelField({
    required this.name,
    required this.wireName,
    required this.type,
    required this.required,
    this.description,
    this.defaultValue,
  });

  final String name;
  final String wireName;
  final DartType type;
  final bool required;
  final String? description;
  final Object? defaultValue;
}

class EnumValue {
  const EnumValue({required this.name, required this.rawValue});

  final String name;
  final Object rawValue;
}

class UnionCase {
  const UnionCase({
    required this.caseName,
    required this.wireValue,
    required this.type,
    required this.originalName,
  });

  final String caseName;
  final String wireValue;
  final DartType type;
  final String originalName;
}

class ModelSpec {
  ModelSpec({
    required this.name,
    required this.originalName,
    required this.kind,
    List<ModelField>? fields,
    List<EnumValue>? enumValues,
    List<UnionCase>? unionCases,
    this.discriminatorKey,
    this.description,
  }) : fields = fields ?? <ModelField>[],
       enumValues = enumValues ?? <EnumValue>[],
       unionCases = unionCases ?? <UnionCase>[],
       usages = <UsageKind>{};

  final String name;
  final String originalName;
  final ModelKind kind;
  final List<ModelField> fields;
  final List<EnumValue> enumValues;
  final List<UnionCase> unionCases;
  final String? discriminatorKey;
  final String? description;
  final Set<UsageKind> usages;

  ModelCategory get category {
    if (kind == ModelKind.enumType) {
      return ModelCategory.enums;
    }
    if (usages.contains(UsageKind.shared) ||
        (usages.contains(UsageKind.request) &&
            usages.contains(UsageKind.result))) {
      return ModelCategory.shared;
    }
    if (usages.contains(UsageKind.result)) {
      return ModelCategory.result;
    }
    if (usages.contains(UsageKind.request)) {
      return ModelCategory.request;
    }
    return ModelCategory.shared;
  }
}

class ApiParameter {
  const ApiParameter({
    required this.name,
    required this.wireName,
    required this.location,
    required this.type,
    required this.required,
    this.description,
    this.defaultValue,
  });

  final String name;
  final String wireName;
  final String location;
  final DartType type;
  final bool required;
  final String? description;
  final Object? defaultValue;
}

class ApiMultipartField {
  const ApiMultipartField({
    required this.name,
    required this.wireName,
    required this.type,
    required this.required,
    this.description,
    this.contentType,
  });

  final String name;
  final String wireName;
  final DartType type;
  final bool required;
  final String? description;
  final String? contentType;
}

class ApiRequestBody {
  const ApiRequestBody({
    required this.kind,
    required this.required,
    required this.parameterName,
    this.type,
    this.contentType,
    this.multipartFields = const <ApiMultipartField>[],
  });

  final ApiRequestBodyKind kind;
  final DartType? type;
  final bool required;
  final String parameterName;
  final String? contentType;
  final List<ApiMultipartField> multipartFields;
}

class ApiOperation {
  const ApiOperation({
    required this.path,
    required this.method,
    required this.tag,
    required this.version,
    required this.methodName,
    required this.returnType,
    required this.parameters,
    this.requestBody,
    this.summary,
    this.description,
    this.deprecated = false,
  });

  final String path;
  final String method;
  final String tag;
  final String version;
  final String methodName;
  final DartType returnType;
  final List<ApiParameter> parameters;
  final ApiRequestBody? requestBody;
  final String? summary;
  final String? description;
  final bool deprecated;
}

class ParsedApiDocument {
  const ParsedApiDocument({
    required this.models,
    required this.operations,
    required this.sourceDocuments,
  });

  final Map<String, ModelSpec> models;
  final List<ApiOperation> operations;
  final List<String> sourceDocuments;
}

class GeneratedFile {
  const GeneratedFile({required this.path, required this.content});

  final String path;
  final String content;
}

class GeneratedBundle {
  const GeneratedBundle({
    required this.files,
    required this.operationsCount,
    required this.modelsCount,
  });

  final List<GeneratedFile> files;
  final int operationsCount;
  final int modelsCount;
}

class GenerationResult {
  const GenerationResult({
    required this.configPath,
    required this.sourceDocuments,
    required this.writtenFiles,
    required this.operationsCount,
    required this.modelsCount,
    required this.dryRun,
  });

  final String? configPath;
  final List<String> sourceDocuments;
  final List<String> writtenFiles;
  final int operationsCount;
  final int modelsCount;
  final bool dryRun;
}
