import 'dart:convert';

import 'package:yaml/yaml.dart';

const Set<String> dartKeywords = {
  'abstract',
  'as',
  'assert',
  'async',
  'await',
  'base',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'covariant',
  'default',
  'deferred',
  'do',
  'dynamic',
  'else',
  'enum',
  'export',
  'extends',
  'extension',
  'external',
  'factory',
  'false',
  'final',
  'finally',
  'for',
  'Function',
  'get',
  'hide',
  'if',
  'implements',
  'import',
  'in',
  'interface',
  'is',
  'late',
  'library',
  'mixin',
  'new',
  'null',
  'of',
  'on',
  'operator',
  'part',
  'required',
  'rethrow',
  'return',
  'sealed',
  'set',
  'show',
  'static',
  'super',
  'switch',
  'sync',
  'this',
  'throw',
  'true',
  'try',
  'typedef',
  'var',
  'void',
  'when',
  'while',
  'with',
  'yield',
};

final RegExp _leadingAcronymBoundary = RegExp(r'([A-Z]+)([A-Z][a-z])');
final RegExp _camelBoundary = RegExp(r'([a-z0-9])([A-Z])');
final RegExp _nonWordChars = RegExp(r'[^A-Za-z0-9]+');
final RegExp _multiSpace = RegExp(r'\s+');
const List<String> _knownSnakeCaseAcronyms = <String>[
  'api',
  'http',
  'https',
  'iot',
  'jwt',
  'mqtt',
  'uri',
  'url',
  'uuid',
];

List<String> splitWords(String input) {
  final normalized = input
      .replaceAllMapped(
        _leadingAcronymBoundary,
        (match) => '${match.group(1)} ${match.group(2)}',
      )
      .replaceAllMapped(
        _camelBoundary,
        (match) => '${match.group(1)} ${match.group(2)}',
      )
      .replaceAll(_nonWordChars, ' ')
      .trim();

  if (normalized.isEmpty) {
    return const [];
  }

  return normalized
      .split(_multiSpace)
      .where((part) => part.isNotEmpty)
      .toList(growable: false);
}

String toPascalCase(String input) {
  final words = splitWords(input);
  if (words.isEmpty) {
    return 'GeneratedValue';
  }

  final value = words
      .map(
        (word) =>
            word.substring(0, 1).toUpperCase() +
            word.substring(1).toLowerCase(),
      )
      .join();
  return sanitizeIdentifier(value, fallback: 'GeneratedValue');
}

String toCamelCase(String input) {
  final pascal = toPascalCase(input);
  if (pascal.isEmpty) {
    return 'generatedValue';
  }
  final value = pascal.substring(0, 1).toLowerCase() + pascal.substring(1);
  return sanitizeIdentifier(value, fallback: 'generatedValue');
}

String toSnakeCase(String input) {
  final words = _mergeSnakeCaseAcronyms(splitWords(input));
  if (words.isEmpty) {
    return 'generated_value';
  }
  return words.map((word) => word.toLowerCase()).join('_');
}

List<String> _mergeSnakeCaseAcronyms(List<String> words) {
  if (words.length < 2) {
    return words;
  }

  final merged = <String>[];
  var index = 0;
  while (index < words.length) {
    final acronym = _matchSnakeCaseAcronym(words, index);
    if (acronym != null) {
      merged.add(acronym.acronym);
      index = acronym.endIndex;
      continue;
    }
    merged.add(words[index]);
    index += 1;
  }
  return merged;
}

_SnakeCaseAcronymMatch? _matchSnakeCaseAcronym(List<String> words, int start) {
  for (final acronym in _knownSnakeCaseAcronyms) {
    var combined = '';
    for (var end = start; end < words.length && end < start + 4; end += 1) {
      combined += words[end].toLowerCase();
      if (combined == acronym) {
        return _SnakeCaseAcronymMatch(acronym: acronym, endIndex: end + 1);
      }
      if (acronym.startsWith(combined) == false) {
        break;
      }
    }
  }
  return null;
}

class _SnakeCaseAcronymMatch {
  const _SnakeCaseAcronymMatch({required this.acronym, required this.endIndex});

  final String acronym;
  final int endIndex;
}

String sanitizeIdentifier(String raw, {required String fallback}) {
  var value = raw.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '');
  if (value.isEmpty) {
    value = fallback;
  }
  if (RegExp(r'^\d').hasMatch(value)) {
    value = 'v$value';
  }
  if (dartKeywords.contains(value)) {
    value = '${value}Value';
  }
  return value;
}

String escapeDartString(String value) {
  return value
      .replaceAll('\\', r'\\')
      .replaceAll("'", r"\'")
      .replaceAll('\n', r'\n');
}

Map<String, dynamic> yamlToMap(dynamic value) {
  if (value is YamlMap) {
    return value.map(
      (key, dynamic innerValue) =>
          MapEntry(key.toString(), yamlValueToDynamic(innerValue)),
    );
  }
  if (value is Map) {
    return value.map(
      (key, dynamic innerValue) =>
          MapEntry(key.toString(), yamlValueToDynamic(innerValue)),
    );
  }
  return <String, dynamic>{};
}

dynamic yamlValueToDynamic(dynamic value) {
  if (value is YamlMap || value is Map) {
    return yamlToMap(value);
  }
  if (value is YamlList || value is List) {
    return [
      for (final item in value as Iterable<dynamic>) yamlValueToDynamic(item),
    ];
  }
  return value;
}

Map<String, dynamic> deepMergeMaps(
  Map<String, dynamic> base,
  Map<String, dynamic> override,
) {
  final result = Map<String, dynamic>.from(base);
  for (final entry in override.entries) {
    final existing = result[entry.key];
    final incoming = entry.value;
    if (existing is Map<String, dynamic> && incoming is Map<String, dynamic>) {
      result[entry.key] = deepMergeMaps(existing, incoming);
    } else {
      result[entry.key] = incoming;
    }
  }
  return result;
}

bool isHttpUrl(String value) {
  return value.startsWith('http://') || value.startsWith('https://');
}

Map<String, dynamic> decodeStructuredDocument(String content) {
  final trimmed = content.trimLeft();
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    final decoded = jsonDecode(content);
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    throw const FormatException('OpenAPI 根节点必须是对象。');
  }

  final yaml = loadYaml(content);
  final mapped = yamlToMap(yaml);
  if (mapped.isEmpty) {
    throw const FormatException('无法解析 OpenAPI 文档内容。');
  }
  return mapped;
}
