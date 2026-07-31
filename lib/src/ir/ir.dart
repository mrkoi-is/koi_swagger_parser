import '../diagnostic/diagnostic.dart';

/// Structural form used to render a parsed OpenAPI schema.
enum ModelKind {
  /// A class-like schema with named fields.
  object,

  /// A finite set of serialized values.
  enumType,

  /// A wrapper selecting one of several schema branches.
  unionType,
}

/// Strategy used to select and decode union branches.
enum UnionMode {
  /// Selects branches using an OpenAPI discriminator property.
  discriminated,

  /// Requires exactly one branch to match.
  oneOf,

  /// Accepts any structurally compatible branch.
  anyOf,
}

/// Output directory group assigned to a generated model.
enum ModelCategory {
  /// Models used only in request data.
  request,

  /// Models used only in response data.
  result,

  /// Models shared by request and response data.
  shared,

  /// Generated enum declarations.
  enums,
}

/// Direction in which an OpenAPI schema is used.
enum UsageKind {
  /// The schema participates in request serialization.
  request,

  /// The schema participates in response deserialization.
  result,

  /// The schema is explicitly shared across both directions.
  shared,
}

/// Canonical Dart type shape represented in the generator IR.
enum TypeKind {
  /// A named Dart type, optionally with generic arguments.
  named,

  /// A Dart `List` type.
  list,

  /// A string-keyed Dart `Map` type.
  map,

  /// The Dart `dynamic` type.
  dynamicType,

  /// The Dart `Object` type.
  objectType,

  /// The Dart `void` type.
  voidType,
}

/// Wire encoding selected for an OpenAPI request body.
enum ApiRequestBodyKind {
  /// JSON or another JSON-compatible media type.
  json,

  /// A `multipart/form-data` body.
  multipart,

  /// An `application/x-www-form-urlencoded` body.
  formUrlEncoded,

  /// A binary request body.
  binary,
}

/// OpenAPI parameter serialization style retained by the transport IR.
enum ApiParameterStyle {
  /// Path-segment parameters prefixed with a semicolon.
  matrix,

  /// Dot-prefixed path-segment parameters.
  label,

  /// Form-style query or cookie parameters.
  form,

  /// Comma-delimited path or header parameters.
  simple,

  /// Space-delimited query arrays.
  spaceDelimited,

  /// Pipe-delimited query arrays.
  pipeDelimited,

  /// Object-shaped query parameters encoded as nested keys.
  deepObject,
}

/// Decoder category selected for an OpenAPI response body.
enum ApiResponseBodyKind {
  /// The response has no body.
  none,

  /// The body uses JSON or a JSON-compatible media type.
  json,

  /// The body is decoded as text.
  text,

  /// The body is decoded as an in-memory byte list.
  bytes,

  /// The body is exposed as a byte stream.
  stream,

  /// The media type is retained without a specialized decoder.
  other,
}

/// Supported OpenAPI security-scheme categories.
enum ApiSecuritySchemeType {
  /// HTTP authentication such as Basic or Bearer.
  http,

  /// An API key supplied through a header, query, or cookie.
  apiKey,

  /// An OAuth 2.0 flow declaration.
  oauth2,

  /// An OpenID Connect discovery-based scheme.
  openIdConnect,

  /// Mutual TLS authentication.
  mutualTls,

  /// An unrecognized scheme retained only as metadata.
  unknown,
}

/// A renderable Dart type with nullability and generic arguments.
class DartType {
  /// Creates a named type such as `User` or `Future<User>`.
  const DartType.named(
    this.name, {
    this.nullable = false,
    this.arguments = const <DartType>[],
  }) : kind = TypeKind.named;

  /// Creates a `List` whose element type is [itemType].
  DartType.list(DartType itemType, {this.nullable = false})
    : kind = TypeKind.list,
      name = 'List',
      arguments = <DartType>[itemType];

  /// Creates a string-keyed `Map` whose value type is [valueType].
  DartType.map(DartType valueType, {this.nullable = false})
    : kind = TypeKind.map,
      name = 'Map',
      arguments = <DartType>[const DartType.named('String'), valueType];

  /// Creates the Dart `dynamic` type.
  const DartType.dynamicType({this.nullable = false})
    : kind = TypeKind.dynamicType,
      name = 'dynamic',
      arguments = const <DartType>[];

  /// Creates the Dart `Object` type.
  const DartType.objectType({this.nullable = false})
    : kind = TypeKind.objectType,
      name = 'Object',
      arguments = const <DartType>[];

  /// Creates the non-nullable Dart `void` type.
  const DartType.voidType()
    : kind = TypeKind.voidType,
      name = 'void',
      arguments = const <DartType>[],
      nullable = false;

  /// Structural category of this type.
  final TypeKind kind;

  /// Base Dart type name before generic arguments and nullability.
  final String name;

  /// Generic type arguments in source order.
  final List<DartType> arguments;

  /// Whether rendered values may be `null`.
  final bool nullable;

  /// Returns an equivalent nullable type when nullability is meaningful.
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

  /// Whether this type is a list or map collection.
  bool get isCollection => kind == TypeKind.list || kind == TypeKind.map;

  /// Renders this type as valid Dart source.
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

  /// Returns named types shared with [candidates], including nested arguments.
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

  /// Returns every named type used by this type and its generic arguments.
  Set<String> collectNamedNames() {
    final result = <String>{};
    if (kind == TypeKind.named) {
      result.add(name);
    }
    for (final argument in arguments) {
      result.addAll(argument.collectNamedNames());
    }
    return result;
  }
}

/// A generated model property and its serialization metadata.
class ModelField {
  /// Creates a model field parsed from an OpenAPI property.
  const ModelField({
    required this.name,
    required this.wireName,
    required this.type,
    required this.required,
    this.schemaNullable = false,
    this.readOnly = false,
    this.writeOnly = false,
    this.constraints = const <String, Object?>{},
    this.description,
    this.defaultValue,
  });

  /// Sanitized Dart field name.
  final String name;

  /// Serialized property name from the OpenAPI document.
  final String wireName;

  /// Dart type used by generated source.
  final DartType type;

  /// Whether the containing schema lists this property as required.
  final bool required;

  /// Whether the source schema explicitly permits `null`.
  final bool schemaNullable;

  /// Whether the property is present only during deserialization.
  final bool readOnly;

  /// Whether the property is present only during serialization.
  final bool writeOnly;

  /// Validation keywords retained for generation or downstream inspection.
  final Map<String, Object?> constraints;

  /// Human-readable OpenAPI property description.
  final String? description;

  /// Default value declared by the source schema.
  final Object? defaultValue;

  /// Whether serialized input may omit this field.
  bool get allowsAbsent => !required;
}

/// A generated enum member and its serialized wire value.
class EnumValue {
  /// Creates an enum member.
  const EnumValue({
    required this.name,
    required this.rawValue,
    this.description,
    this.isFallback = false,
  });

  /// Sanitized Dart member name.
  final String name;

  /// Value serialized to and deserialized from the wire format.
  final Object rawValue;

  /// Human-readable description for generated API documentation.
  final String? description;

  /// Whether this member receives unknown wire values.
  final bool isFallback;
}

/// One branch of a generated discriminated or structural union.
class UnionCase {
  /// Creates a union branch.
  const UnionCase({
    required this.caseName,
    required this.wireValue,
    required this.type,
    required this.originalName,
    this.matchKind = UnionMatchKind.object,
    this.requiredProperties = const <String>[],
    this.allowedValues = const <Object>[],
  });

  /// Sanitized case name used by the generated wrapper.
  final String caseName;

  /// Discriminator value selecting this branch when applicable.
  final String wireValue;

  /// Dart payload type represented by this branch.
  final DartType type;

  /// Original component or inline schema name.
  final String originalName;

  /// Runtime value shape used for structural matching.
  final UnionMatchKind matchKind;

  /// Object properties required for this branch to match.
  final List<String> requiredProperties;

  /// Literal values accepted by this branch.
  final List<Object> allowedValues;
}

/// Runtime JSON shape used to match a union branch.
enum UnionMatchKind {
  /// A JSON string.
  string,

  /// A JSON integer.
  integer,

  /// Any JSON number.
  number,

  /// A JSON boolean.
  boolean,

  /// A JSON object.
  object,

  /// A JSON array.
  array,

  /// The JSON `null` value.
  nullValue,

  /// Any JSON value.
  any,
}

/// Complete generator metadata for one model declaration.
class ModelSpec {
  /// Creates a model specification with mutable usage classification.
  ModelSpec({
    required this.name,
    required this.originalName,
    required this.kind,
    List<ModelField>? fields,
    List<EnumValue>? enumValues,
    List<UnionCase>? unionCases,
    this.discriminatorKey,
    this.unionMode = UnionMode.discriminated,
    this.description,
    this.additionalPropertiesType,
  }) : fields = fields ?? <ModelField>[],
       enumValues = enumValues ?? <EnumValue>[],
       unionCases = unionCases ?? <UnionCase>[],
       usages = <UsageKind>{};

  /// Sanitized generated Dart type name.
  final String name;

  /// Original component or inline schema name.
  final String originalName;

  /// Structural form of this model.
  final ModelKind kind;

  /// Object properties when [kind] is [ModelKind.object].
  final List<ModelField> fields;

  /// Enum members when [kind] is [ModelKind.enumType].
  final List<EnumValue> enumValues;

  /// Union branches when [kind] is [ModelKind.unionType].
  final List<UnionCase> unionCases;

  /// Serialized property used to select a discriminated union branch.
  final String? discriminatorKey;

  /// Branch-selection semantics for a union model.
  final UnionMode unionMode;

  /// Human-readable schema description.
  final String? description;

  /// Value type for undeclared object properties, when supported.
  DartType? additionalPropertiesType;

  /// Request and response directions that reference this model.
  final Set<UsageKind> usages;

  /// Output group derived from [kind] and [usages].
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

/// A path, query, header, or cookie parameter for a generated operation.
class ApiParameter {
  /// Creates an operation parameter with resolved serialization semantics.
  const ApiParameter({
    required this.name,
    required this.wireName,
    required this.location,
    required this.type,
    required this.required,
    required this.style,
    required this.explode,
    this.allowReserved = false,
    this.contentType,
    this.description,
    this.defaultValue,
  });

  /// Sanitized Dart argument name.
  final String name;

  /// Parameter name used on the wire.
  final String wireName;

  /// OpenAPI parameter location such as `path` or `query`.
  final String location;

  /// Generated Dart argument type.
  final DartType type;

  /// Whether callers must provide the parameter.
  final bool required;

  /// OpenAPI serialization style.
  final ApiParameterStyle style;

  /// Whether arrays and objects expand into separate wire values.
  final bool explode;

  /// Whether reserved characters remain unescaped for query parameters.
  final bool allowReserved;

  /// Media type used by a content-based parameter.
  final String? contentType;

  /// Human-readable OpenAPI parameter description.
  final String? description;

  /// Default value declared by the parameter schema.
  final Object? defaultValue;

  /// Returns a copy with Dart argument name [value].
  ApiParameter withName(String value) {
    return ApiParameter(
      name: value,
      wireName: wireName,
      location: location,
      type: type,
      required: required,
      style: style,
      explode: explode,
      allowReserved: allowReserved,
      contentType: contentType,
      description: description,
      defaultValue: defaultValue,
    );
  }
}

/// One field in a multipart or form-url-encoded request body.
class ApiMultipartField {
  /// Creates a structured request-body field.
  const ApiMultipartField({
    required this.name,
    required this.wireName,
    required this.type,
    required this.required,
    this.description,
    this.contentType,
  });

  /// Sanitized Dart argument or local variable name.
  final String name;

  /// Field name used on the wire.
  final String wireName;

  /// Generated Dart value type.
  final DartType type;

  /// Whether callers must provide this field.
  final bool required;

  /// Human-readable schema description.
  final String? description;

  /// Optional per-field media type.
  final String? contentType;
}

/// Parsed request body for a generated operation.
class ApiRequestBody {
  /// Creates a request body with its selected wire encoding.
  const ApiRequestBody({
    required this.kind,
    required this.required,
    required this.parameterName,
    this.type,
    this.contentType,
    this.multipartFields = const <ApiMultipartField>[],
    this.formFields = const <ApiMultipartField>[],
  });

  /// Wire encoding used by the request body.
  final ApiRequestBodyKind kind;

  /// Dart payload type for non-structured request bodies.
  final DartType? type;

  /// Whether callers must supply the body.
  final bool required;

  /// Sanitized Dart parameter name.
  final String parameterName;

  /// Selected request media type.
  final String? contentType;

  /// Fields emitted for a multipart request.
  final List<ApiMultipartField> multipartFields;

  /// Fields emitted for a form-url-encoded request.
  final List<ApiMultipartField> formFields;
}

/// One response header retained in operation metadata.
class ApiResponseHeader {
  /// Creates a parsed response header.
  const ApiResponseHeader({
    required this.name,
    required this.type,
    required this.required,
    this.description,
  });

  /// Header name used on the wire.
  final String name;

  /// Generated Dart value type.
  final DartType type;

  /// Whether the response declares this header as required.
  final bool required;

  /// Human-readable OpenAPI header description.
  final String? description;
}

/// One declared response for a generated operation.
class ApiResponse {
  /// Creates a parsed operation response.
  const ApiResponse({
    required this.statusCode,
    required this.isSuccess,
    required this.isDefault,
    required this.bodyKind,
    required this.bodyType,
    this.contentType,
    this.description,
    this.headers = const <ApiResponseHeader>[],
  });

  /// OpenAPI response key such as `200`, `2XX`, or `default`.
  final String statusCode;

  /// Whether this response is an explicit successful status.
  final bool isSuccess;

  /// Whether this is the OpenAPI `default` response.
  final bool isDefault;

  /// Decoder category selected for the response body.
  final ApiResponseBodyKind bodyKind;

  /// Generated Dart type of the decoded response body.
  final DartType bodyType;

  /// Selected response media type.
  final String? contentType;

  /// Human-readable OpenAPI response description.
  final String? description;

  /// Parsed response headers.
  final List<ApiResponseHeader> headers;

  /// Whether this response declares a decodable body.
  bool get hasBody => bodyKind != ApiResponseBodyKind.none;
}

/// A resolved OpenAPI server URL and its substituted variables.
class ApiServer {
  /// Creates a server metadata entry.
  const ApiServer({
    required this.url,
    this.description,
    this.variables = const <String, String>{},
  });

  /// Server URL after applying declared variable defaults.
  final String url;

  /// Human-readable server description.
  final String? description;

  /// Resolved server-variable values keyed by variable name.
  final Map<String, String> variables;
}

/// A parsed OpenAPI security scheme retained for client integration.
class ApiSecurityScheme {
  /// Creates a security-scheme metadata entry.
  const ApiSecurityScheme({
    required this.name,
    required this.type,
    this.scheme,
    this.bearerFormat,
    this.parameterName,
    this.location,
    this.description,
    this.openIdConnectUrl,
    this.oauthScopes = const <String>[],
  });

  /// Component name of the security scheme.
  final String name;

  /// Normalized security-scheme category.
  final ApiSecuritySchemeType type;

  /// HTTP authentication scheme such as `basic` or `bearer`.
  final String? scheme;

  /// Optional bearer token format hint.
  final String? bearerFormat;

  /// Wire parameter name for an API-key scheme.
  final String? parameterName;

  /// Wire location for an API-key scheme.
  final String? location;

  /// Human-readable security-scheme description.
  final String? description;

  /// Discovery URL for an OpenID Connect scheme.
  final String? openIdConnectUrl;

  /// OAuth scopes declared across supported flows.
  final List<String> oauthScopes;
}

/// One AND-group inside an OpenAPI security requirement list.
class ApiSecurityRequirement {
  /// Creates a requirement mapping scheme names to requested scopes.
  const ApiSecurityRequirement({required this.schemes});

  /// Required schemes and their OAuth scopes.
  final Map<String, List<String>> schemes;

  /// Whether this requirement permits a request without credentials.
  bool get allowsAnonymous => schemes.isEmpty;
}

/// Complete transport and type metadata for one generated API operation.
class ApiOperation {
  /// Creates a parsed API operation.
  const ApiOperation({
    required this.path,
    required this.method,
    required this.tag,
    required this.version,
    required this.methodName,
    required this.returnType,
    required this.parameters,
    this.responses = const <ApiResponse>[],
    this.primaryResponseStatusCode,
    this.serverUrl,
    this.security = const <ApiSecurityRequirement>[],
    this.requestBody,
    this.summary,
    this.description,
    this.deprecated = false,
  });

  /// OpenAPI path template.
  final String path;

  /// Lowercase HTTP method.
  final String method;

  /// Selected OpenAPI tag used for grouping.
  final String tag;

  /// API version used in generated output paths.
  final String version;

  /// Sanitized generated Dart method name.
  final String methodName;

  /// Generated method return type.
  final DartType returnType;

  /// Path, query, header, and cookie parameters.
  final List<ApiParameter> parameters;

  /// All declared operation responses.
  final List<ApiResponse> responses;

  /// Status key selected as the primary successful response.
  final String? primaryResponseStatusCode;

  /// Operation- or path-level server override.
  final String? serverUrl;

  /// Alternative security requirements; list entries are combined with OR.
  final List<ApiSecurityRequirement> security;

  /// Parsed request body, when present.
  final ApiRequestBody? requestBody;

  /// Short OpenAPI operation summary.
  final String? summary;

  /// Detailed OpenAPI operation description.
  final String? description;

  /// Whether the OpenAPI operation is deprecated.
  final bool deprecated;

  /// Selected successful response, preferring [primaryResponseStatusCode].
  ApiResponse? get primarySuccessResponse {
    final selectedStatusCode = primaryResponseStatusCode;
    if (selectedStatusCode != null) {
      for (final response in responses) {
        if (response.statusCode == selectedStatusCode) {
          return response;
        }
      }
    }
    for (final response in responses) {
      if (response.isSuccess && response.hasBody) {
        return response;
      }
    }
    for (final response in responses) {
      if (response.isSuccess) {
        return response;
      }
    }
    return null;
  }
}

/// Deterministic intermediate representation of all selected API content.
class ParsedApiDocument {
  /// Creates a parsed document ready for Dart rendering.
  const ParsedApiDocument({
    required this.models,
    required this.operations,
    required this.sourceDocuments,
    this.servers = const <ApiServer>[],
    this.securitySchemes = const <String, ApiSecurityScheme>{},
    this.globalSecurity = const <ApiSecurityRequirement>[],
    this.dependencyDocuments = const <String>[],
    this.diagnostics = const <KoiDiagnostic>[],
  });

  /// Generated models keyed by sanitized Dart type name.
  final Map<String, ModelSpec> models;

  /// Selected operations in deterministic output order.
  final List<ApiOperation> operations;

  /// Canonical root OpenAPI documents.
  final List<String> sourceDocuments;

  /// Root-level resolved servers.
  final List<ApiServer> servers;

  /// Parsed security schemes keyed by component name.
  final Map<String, ApiSecurityScheme> securitySchemes;

  /// Root-level alternative security requirements.
  final List<ApiSecurityRequirement> globalSecurity;

  /// External documents loaded through references.
  final List<String> dependencyDocuments;

  /// Informational and warning diagnostics retained during parsing.
  final List<KoiDiagnostic> diagnostics;
}

/// One rendered source file before lifecycle writes are applied.
class GeneratedFile {
  /// Creates a rendered file at [path] with [content].
  const GeneratedFile({required this.path, required this.content});

  /// Absolute destination path.
  final String path;

  /// Complete generated Dart source.
  final String content;
}

/// Rendered files and aggregate counts from one generation pass.
class GeneratedBundle {
  /// Creates a generated bundle.
  const GeneratedBundle({
    required this.files,
    required this.operationsCount,
    required this.modelsCount,
  });

  /// Rendered files ready for lifecycle processing.
  final List<GeneratedFile> files;

  /// Number of operations included in this bundle.
  final int operationsCount;

  /// Number of models included in this bundle.
  final int modelsCount;
}

/// Summarizes the output and diagnostics of one generation run.
class GenerationResult {
  /// Creates a generation result.
  const GenerationResult({
    required this.configPath,
    required this.sourceDocuments,
    required this.writtenFiles,
    required this.operationsCount,
    required this.modelsCount,
    required this.dryRun,
    this.generatedFiles = const <String>[],
    this.deletedFiles = const <String>[],
    this.wouldWriteFiles = const <String>[],
    this.wouldDeleteFiles = const <String>[],
    this.skippedUnchanged = false,
    this.manifestPath,
    this.dependencyDocuments = const <String>[],
    this.diagnostics = const <KoiDiagnostic>[],
  });

  /// The resolved configuration file path, or `null` when defaults were used.
  final String? configPath;

  /// Root OpenAPI documents loaded for this run.
  final List<String> sourceDocuments;

  /// All files represented by the generated output bundle.
  final List<String> generatedFiles;

  /// Files written or updated during this run.
  final List<String> writtenFiles;

  /// Stale generated files deleted during this run.
  final List<String> deletedFiles;

  /// Files that would be written when [dryRun] is `true`.
  final List<String> wouldWriteFiles;

  /// Files that would be deleted when [dryRun] is `true`.
  final List<String> wouldDeleteFiles;

  /// Whether generation skipped writing because all output was unchanged.
  final bool skippedUnchanged;

  /// Path to the generated-file lifecycle manifest, when one is configured.
  final String? manifestPath;

  /// Number of OpenAPI operations included in generated output.
  final int operationsCount;

  /// Number of OpenAPI models included in generated output.
  final int modelsCount;

  /// Whether this run only calculated changes without modifying files.
  final bool dryRun;

  /// Referenced OpenAPI documents loaded in addition to [sourceDocuments].
  final List<String> dependencyDocuments;

  /// Informational and warning diagnostics retained for this run.
  final List<KoiDiagnostic> diagnostics;
}
