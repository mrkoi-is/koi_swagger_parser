import 'dart:convert';

import 'package:path/path.dart' as p;

import '../diagnostic/diagnostic.dart';
import '../util/utils.dart';

/// Merges resolved OpenAPI roots while diagnosing semantic conflicts.
class OpenApiDocumentMerger {
  /// Creates a merger that reports issues to [diagnostics].
  OpenApiDocumentMerger(this.diagnostics);

  static const Set<String> _httpMethods = <String>{
    'get',
    'put',
    'post',
    'delete',
    'options',
    'head',
    'patch',
    'trace',
  };

  /// Destination for merge warnings and errors.
  final KoiDiagnosticBag diagnostics;

  /// Merges [incoming] into [base] using deterministic conflict handling.
  Map<String, dynamic> merge(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming, {
    required String source,
  }) {
    final prepared = _deepCopyMap(incoming);
    _validateVersions(base, prepared, source);
    _renameConflictingComponents(base, prepared, source);
    _validatePathConflicts(base, prepared, source);

    final baseInfo = base['info'];
    if (baseInfo != null &&
        prepared['info'] != null &&
        !_structurallyEqual(baseInfo, prepared['info'])) {
      diagnostics.warning(
        'openapi.multisource_info_ignored',
        'The source documents define different info objects; the merged '
            'document keeps the info object from the first root document.',
        source: source,
        location: r'$.info',
      );
    }

    final result = deepMergeMaps(base, prepared);
    if (baseInfo != null) {
      result['info'] = baseInfo;
    }
    if (base['openapi'] != null) {
      result['openapi'] = base['openapi'];
    }
    return result;
  }

  void _validateVersions(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming,
    String source,
  ) {
    final baseVersion = base['openapi']?.toString();
    final incomingVersion = incoming['openapi']?.toString();
    if (baseVersion == null || incomingVersion == null) {
      return;
    }
    String family(String version) {
      final parts = version.split('.');
      return parts.length < 2 ? version : '${parts[0]}.${parts[1]}';
    }

    if (family(baseVersion) != family(incomingVersion)) {
      diagnostics.error(
        'openapi.multisource_version_conflict',
        'Cannot merge OpenAPI $baseVersion and OpenAPI $incomingVersion '
            'documents.',
        source: source,
        location: r'$.openapi',
      );
    }
  }

  void _renameConflictingComponents(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming,
    String source,
  ) {
    final baseComponents = base['components'];
    final incomingComponents = incoming['components'];
    if (baseComponents is! Map || incomingComponents is! Map) {
      return;
    }

    for (final groupEntry in incomingComponents.entries.toList()) {
      final kind = groupEntry.key.toString();
      final incomingGroup = groupEntry.value;
      final baseGroup = baseComponents[kind];
      if (incomingGroup is! Map || baseGroup is! Map) {
        continue;
      }

      for (final componentEntry in incomingGroup.entries.toList()) {
        final name = componentEntry.key.toString();
        if (!baseGroup.containsKey(name)) {
          continue;
        }
        if (_structurallyEqual(baseGroup[name], componentEntry.value)) {
          incomingGroup.remove(componentEntry.key);
          continue;
        }

        final renamed = _uniqueComponentName(
          source,
          name,
          baseGroup.keys,
          incomingGroup.keys,
        );
        incomingGroup
          ..remove(componentEntry.key)
          ..[renamed] = componentEntry.value;

        final oldRef =
            '#/components/${_escapePointerSegment(kind)}/'
            '${_escapePointerSegment(name)}';
        final newRef =
            '#/components/${_escapePointerSegment(kind)}/'
            '${_escapePointerSegment(renamed)}';
        _rewriteRefs(incoming, oldRef, newRef);
        diagnostics.warning(
          'openapi.multisource_component_renamed',
          'Component `$kind/$name` conflicts with an earlier source and was '
              'renamed to `$renamed`.',
          source: source,
          location: '#/components/$kind/$name',
        );
      }
    }
  }

  void _validatePathConflicts(
    Map<String, dynamic> base,
    Map<String, dynamic> incoming,
    String source,
  ) {
    final basePaths = base['paths'];
    final incomingPaths = incoming['paths'];
    if (basePaths is! Map || incomingPaths is! Map) {
      return;
    }

    for (final pathEntry in incomingPaths.entries) {
      final path = pathEntry.key.toString();
      final incomingPathItem = pathEntry.value;
      final basePathItem = basePaths[path];
      if (incomingPathItem is! Map || basePathItem is! Map) {
        continue;
      }

      for (final method in _httpMethods) {
        if (basePathItem[method] != null && incomingPathItem[method] != null) {
          diagnostics.error(
            'openapi.multisource_operation_conflict',
            'Multiple source documents define '
                '`${method.toUpperCase()} $path`.',
            source: source,
            location: '\$.paths.$path.$method',
          );
        }
      }

      final baseParameters = basePathItem['parameters'];
      final incomingParameters = incomingPathItem['parameters'];
      if (baseParameters != null &&
          incomingParameters != null &&
          !_structurallyEqual(baseParameters, incomingParameters)) {
        diagnostics.error(
          'openapi.multisource_path_parameters_conflict',
          'Multiple source documents define conflicting shared parameters '
              'for path `$path`.',
          source: source,
          location: '\$.paths.$path.parameters',
        );
      }
    }
  }

  String _uniqueComponentName(
    String source,
    String originalName,
    Iterable<dynamic> baseNames,
    Iterable<dynamic> incomingNames,
  ) {
    final used = <String>{
      ...baseNames.map((name) => name.toString()),
      ...incomingNames.map((name) => name.toString()),
    };
    final path = isHttpUrl(source) ? Uri.parse(source).path : source;
    final stem = toSnakeCase(p.basenameWithoutExtension(path));
    final prefix = stem.isEmpty ? 'source' : stem;
    final baseName = '${prefix}_$originalName';
    var candidate = baseName;
    var suffix = 1;
    while (used.contains(candidate)) {
      suffix += 1;
      candidate = '$baseName$suffix';
    }
    return candidate;
  }

  void _rewriteRefs(dynamic value, String oldRef, String newRef) {
    if (value is Map) {
      for (final entry in value.entries.toList()) {
        if (entry.key.toString() == r'$ref' && entry.value == oldRef) {
          value[entry.key] = newRef;
        } else {
          _rewriteRefs(entry.value, oldRef, newRef);
        }
      }
      return;
    }
    if (value is List) {
      for (final item in value) {
        _rewriteRefs(item, oldRef, newRef);
      }
    }
  }

  bool _structurallyEqual(dynamic left, dynamic right) {
    return jsonEncode(_canonicalize(left)) == jsonEncode(_canonicalize(right));
  }

  dynamic _canonicalize(dynamic value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return <String, dynamic>{
        for (final key in keys) key: _canonicalize(value[key]),
      };
    }
    if (value is List) {
      return value.map(_canonicalize).toList(growable: false);
    }
    return value;
  }

  Map<String, dynamic> _deepCopyMap(Map<String, dynamic> value) {
    return _deepCopy(value) as Map<String, dynamic>;
  }

  dynamic _deepCopy(dynamic value) {
    if (value is Map) {
      return value.map(
        (key, dynamic item) => MapEntry(key.toString(), _deepCopy(item)),
      );
    }
    if (value is List) {
      return value.map(_deepCopy).toList(growable: true);
    }
    return value;
  }

  String _escapePointerSegment(String value) {
    return value.replaceAll('~', '~0').replaceAll('/', '~1');
  }
}
