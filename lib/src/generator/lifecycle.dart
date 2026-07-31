import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../config/config.dart';
import '../diagnostic/diagnostic.dart';
import '../ir/ir.dart';

/// Generator version stored in generated-file lifecycle manifests.
const String koiSwaggerParserGeneratorVersion = '0.2.0';

/// Schema version used to validate generated-file lifecycle manifests.
const int koiSwaggerParserManifestSchemaVersion = 1;

/// Describes files changed, removed, or planned by a lifecycle pass.
class GenerationLifecycleOutcome {
  /// Creates an immutable lifecycle result.
  const GenerationLifecycleOutcome({
    required this.generatedFiles,
    required this.writtenFiles,
    required this.deletedFiles,
    required this.wouldWriteFiles,
    required this.wouldDeleteFiles,
    required this.skippedUnchanged,
    required this.manifestPath,
    this.diagnostics = const <KoiDiagnostic>[],
  });

  /// Complete set of files owned by the current generated bundle.
  final List<String> generatedFiles;

  /// Files written or updated by this lifecycle pass.
  final List<String> writtenFiles;

  /// Stale generated files deleted by this lifecycle pass.
  final List<String> deletedFiles;

  /// Files that a dry run would write or update.
  final List<String> wouldWriteFiles;

  /// Stale files that a dry run would delete.
  final List<String> wouldDeleteFiles;

  /// Whether unchanged inputs and outputs allowed all writes to be skipped.
  final bool skippedUnchanged;

  /// Absolute path of the manifest controlling generated-file ownership.
  final String manifestPath;

  /// Structured informational and warning diagnostics from the lifecycle pass.
  final List<KoiDiagnostic> diagnostics;
}

/// Applies safe, manifest-backed writes and stale generated-file cleanup.
class GenerationLifecycle {
  /// Creates a lifecycle manager configured by [config].
  const GenerationLifecycle(this.config);

  /// Generation settings and managed output roots.
  final KoiSwaggerConfig config;

  /// Applies [bundle], or calculates its changes when [dryRun] is `true`.
  ///
  /// [postWrite] runs after primary files are written and before their final
  /// hashes are recorded, allowing formatting and build steps to participate
  /// in manifest validation.
  Future<GenerationLifecycleOutcome> apply({
    required GeneratedBundle bundle,
    required Map<String, dynamic> sourceDocument,
    required List<String> sources,
    required List<String> dependencies,
    required bool dryRun,
    required Future<void> Function(List<String> changedFiles) postWrite,
  }) async {
    final diagnostics = KoiDiagnosticBag();
    final files = _normalizeGeneratedFiles(bundle.files, diagnostics);
    diagnostics.throwIfErrors(
      message: 'Generated-file lifecycle validation failed.',
    );

    final manifestFile = File(
      _absoluteConfiguredPath(config.output.manifestPath),
    );
    final previous = await _readManifest(manifestFile, diagnostics);
    final hashes = _LifecycleHashes(
      specHash: _hashCanonical(sourceDocument),
      configHash: _hashCanonical(_configFingerprint()),
      contentHash: _hashCanonical(<Object?>[
        for (final file in files)
          <String, Object?>{
            'path': _portablePath(file.path),
            'content': file.content,
          },
      ]),
    );
    final desiredPaths = files.map((file) => file.path).toSet();
    final previousEntries = _manifestEntries(previous);
    final staleEntries = previousEntries
        .where((entry) => !desiredPaths.contains(entry.path))
        .toList(growable: false);

    final canSkip =
        config.output.skipIfUnchanged &&
        _manifestHashesMatch(previous, hashes) &&
        await _manifestFilesMatch(previous, files);
    if (canSkip) {
      diagnostics.info(
        'lifecycle.unchanged_skipped',
        'The OpenAPI document, configuration, and generated files are '
            'unchanged; writing and post-processing were skipped.',
        source: manifestFile.path,
      );
      return GenerationLifecycleOutcome(
        generatedFiles: files.map((file) => file.path).toList(growable: false),
        writtenFiles: const <String>[],
        deletedFiles: const <String>[],
        wouldWriteFiles: const <String>[],
        wouldDeleteFiles: const <String>[],
        skippedUnchanged: true,
        manifestPath: manifestFile.path,
        diagnostics: diagnostics.diagnostics,
      );
    }

    final wouldWrite = <String>[
      for (final file in files)
        if (!await _fileHasContent(file.path, file.content)) file.path,
    ];
    final wouldDelete = <String>[];
    if (config.output.cleanStaleFiles) {
      for (final entry in staleEntries) {
        if (await _canDeleteStale(entry, diagnostics, reportModified: false)) {
          wouldDelete.add(entry.path);
        }
      }
    }

    if (dryRun) {
      return GenerationLifecycleOutcome(
        generatedFiles: files.map((file) => file.path).toList(growable: false),
        writtenFiles: const <String>[],
        deletedFiles: const <String>[],
        wouldWriteFiles: wouldWrite,
        wouldDeleteFiles: wouldDelete,
        skippedUnchanged: false,
        manifestPath: manifestFile.path,
        diagnostics: diagnostics.diagnostics,
      );
    }

    await manifestFile.parent.create(recursive: true);
    final lockFile = File('${manifestFile.path}.lock');
    final lock = await lockFile.open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      // Another process may have completed while this process waited.
      final lockedPrevious = await _readManifest(manifestFile, diagnostics);
      if (config.output.skipIfUnchanged &&
          _manifestHashesMatch(lockedPrevious, hashes) &&
          await _manifestFilesMatch(lockedPrevious, files)) {
        diagnostics.info(
          'lifecycle.unchanged_skipped_after_lock',
          'Another process completed the same output while this process was '
              'waiting for the generation lock; duplicate writing was skipped.',
          source: manifestFile.path,
        );
        return GenerationLifecycleOutcome(
          generatedFiles: files
              .map((file) => file.path)
              .toList(growable: false),
          writtenFiles: const <String>[],
          deletedFiles: const <String>[],
          wouldWriteFiles: const <String>[],
          wouldDeleteFiles: const <String>[],
          skippedUnchanged: true,
          manifestPath: manifestFile.path,
          diagnostics: diagnostics.diagnostics,
        );
      }

      final lockedEntries = _manifestEntries(lockedPrevious);
      final lockedStaleEntries = lockedEntries
          .where((entry) => !desiredPaths.contains(entry.path))
          .toList(growable: false);
      final writtenFiles = <String>[];
      for (final file in files) {
        if (await _fileHasContent(file.path, file.content)) {
          continue;
        }
        await _atomicWrite(File(file.path), file.content);
        writtenFiles.add(file.path);
      }

      final deletedFiles = <String>[];
      final retainedStaleEntries = <_ManifestFileEntry>[];
      for (final entry in lockedStaleEntries) {
        if (!config.output.cleanStaleFiles) {
          retainedStaleEntries.add(entry);
          continue;
        }
        if (!await _canDeleteStale(entry, diagnostics)) {
          continue;
        }
        final staleFile = File(entry.path);
        if (await staleFile.exists()) {
          await staleFile.delete();
          deletedFiles.add(entry.path);
          await _deleteEmptyGeneratedParents(entry.path);
        }
      }

      await postWrite(List<String>.unmodifiable(writtenFiles));

      final manifestEntries = <Map<String, Object?>>[];
      for (final file in files) {
        final ioFile = File(file.path);
        if (!await ioFile.exists()) {
          diagnostics.error(
            'lifecycle.generated_file_missing',
            'A generated file is missing after post-processing.',
            source: file.path,
          );
          continue;
        }
        manifestEntries.add(<String, Object?>{
          'path': _portablePath(file.path),
          'sha256': await _hashFile(ioFile),
        });
      }
      diagnostics.throwIfErrors(
        message: 'Post-generation file validation failed.',
      );

      final manifest = <String, Object?>{
        'schemaVersion': koiSwaggerParserManifestSchemaVersion,
        'generator': <String, Object?>{
          'name': 'koi_swagger_parser',
          'version': koiSwaggerParserGeneratorVersion,
        },
        'specHash': hashes.specHash,
        'configHash': hashes.configHash,
        'contentHash': hashes.contentHash,
        'sources': sources,
        'dependencies': dependencies,
        'generatedFiles': manifestEntries,
        if (retainedStaleEntries.isNotEmpty)
          'retainedStaleFiles': <Map<String, Object?>>[
            for (final entry in retainedStaleEntries)
              <String, Object?>{
                'path': _portablePath(entry.path),
                'sha256': entry.sha256,
              },
          ],
      };
      await _atomicWrite(
        manifestFile,
        '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
      );

      return GenerationLifecycleOutcome(
        generatedFiles: files.map((file) => file.path).toList(growable: false),
        writtenFiles: List<String>.unmodifiable(writtenFiles),
        deletedFiles: List<String>.unmodifiable(deletedFiles),
        wouldWriteFiles: const <String>[],
        wouldDeleteFiles: const <String>[],
        skippedUnchanged: false,
        manifestPath: manifestFile.path,
        diagnostics: diagnostics.diagnostics,
      );
    } finally {
      try {
        await lock.unlock();
      } on FileSystemException {
        // The descriptor may already be unlocked after an earlier I/O error.
      }
      await lock.close();
    }
  }

  List<GeneratedFile> _normalizeGeneratedFiles(
    List<GeneratedFile> input,
    KoiDiagnosticBag diagnostics,
  ) {
    final byPath = <String, GeneratedFile>{};
    for (final file in input) {
      final path = _absoluteConfiguredPath(file.path);
      if (!_isWithinOutputRoots(path)) {
        diagnostics.error(
          'lifecycle.output_outside_managed_roots',
          'A renderer attempted to write outside the configured '
              'api_dir/models_dir roots.',
          source: path,
        );
        continue;
      }
      final previous = byPath[path];
      if (previous != null && previous.content != file.content) {
        diagnostics.error(
          'lifecycle.duplicate_output_path',
          'Multiple renderers generated different content for the same path.',
          source: path,
        );
        continue;
      }
      byPath[path] = GeneratedFile(path: path, content: file.content);
    }
    return byPath.values.toList(growable: false)
      ..sort((left, right) => left.path.compareTo(right.path));
  }

  Future<Map<String, dynamic>?> _readManifest(
    File file,
    KoiDiagnosticBag diagnostics,
  ) async {
    if (!await file.exists()) {
      return null;
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) {
        throw const FormatException('manifest root is not an object');
      }
      final manifest = decoded.cast<String, dynamic>();
      if (manifest['schemaVersion'] != koiSwaggerParserManifestSchemaVersion) {
        diagnostics.warning(
          'lifecycle.manifest_version_ignored',
          'The manifest schema version is incompatible. A full generation '
              'will run without trusting the old manifest for file deletion.',
          source: file.path,
        );
        return null;
      }
      return manifest;
    } on Object catch (error) {
      diagnostics.warning(
        'lifecycle.manifest_invalid',
        'Unable to read the generation manifest. A full generation will run: '
            '$error',
        source: file.path,
      );
      return null;
    }
  }

  List<_ManifestFileEntry> _manifestEntries(Map<String, dynamic>? manifest) {
    if (manifest == null) {
      return const <_ManifestFileEntry>[];
    }
    final entries = <_ManifestFileEntry>[];
    for (final key in const <String>['generatedFiles', 'retainedStaleFiles']) {
      final rawEntries = manifest[key];
      if (rawEntries is! List) {
        continue;
      }
      for (final rawEntry in rawEntries) {
        if (rawEntry is! Map) {
          continue;
        }
        final rawPath = rawEntry['path']?.toString();
        final hash = rawEntry['sha256']?.toString();
        if (rawPath == null ||
            rawPath.isEmpty ||
            hash == null ||
            hash.isEmpty) {
          continue;
        }
        entries.add(
          _ManifestFileEntry(
            path: _absoluteManifestPath(rawPath),
            sha256: hash,
          ),
        );
      }
    }
    return entries;
  }

  bool _manifestHashesMatch(
    Map<String, dynamic>? manifest,
    _LifecycleHashes hashes,
  ) {
    if (manifest == null) {
      return false;
    }
    final generator = manifest['generator'];
    return generator is Map &&
        generator['version'] == koiSwaggerParserGeneratorVersion &&
        manifest['specHash'] == hashes.specHash &&
        manifest['configHash'] == hashes.configHash &&
        manifest['contentHash'] == hashes.contentHash;
  }

  Future<bool> _manifestFilesMatch(
    Map<String, dynamic>? manifest,
    List<GeneratedFile> files,
  ) async {
    if (manifest == null) {
      return false;
    }
    final rawEntries = manifest['generatedFiles'];
    if (rawEntries is! List || rawEntries.length != files.length) {
      return false;
    }
    final entries = _manifestEntries(<String, dynamic>{
      'generatedFiles': rawEntries,
    });
    if (entries.length != files.length) {
      return false;
    }
    final expectedPaths = files.map((file) => file.path).toSet();
    if (!entries.every((entry) => expectedPaths.contains(entry.path))) {
      return false;
    }
    for (final entry in entries) {
      final file = File(entry.path);
      if (!await file.exists() || await _hashFile(file) != entry.sha256) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _canDeleteStale(
    _ManifestFileEntry entry,
    KoiDiagnosticBag diagnostics, {
    bool reportModified = true,
  }) async {
    final manifestPath = _absoluteConfiguredPath(config.output.manifestPath);
    if (p.equals(entry.path, manifestPath) ||
        p.equals(entry.path, '$manifestPath.lock')) {
      if (reportModified) {
        diagnostics.warning(
          'lifecycle.control_file_not_stale',
          'The old manifest lists a lifecycle control file as generated; '
              'deletion was refused.',
          source: entry.path,
        );
      }
      return false;
    }
    if (!_isWithinOutputRoots(entry.path)) {
      if (reportModified) {
        diagnostics.warning(
          'lifecycle.stale_path_outside_roots',
          'A path in the old manifest is outside the currently managed output '
              'roots; deletion was refused.',
          source: entry.path,
        );
      }
      return false;
    }
    final file = File(entry.path);
    if (!await file.exists()) {
      return false;
    }
    final currentHash = await _hashFile(file);
    if (currentHash != entry.sha256) {
      if (reportModified) {
        diagnostics.warning(
          'lifecycle.stale_file_modified',
          'A stale generated file was modified after the previous generation '
              'and was preserved to avoid data loss. Handle it manually.',
          source: entry.path,
        );
      }
      return false;
    }
    return true;
  }

  bool _isWithinOutputRoots(String path) {
    final normalized = _absoluteConfiguredPath(path);
    return <String>[config.output.apiDir, config.output.modelsDir].any((root) {
      final absoluteRoot = _absoluteConfiguredPath(root);
      return p.equals(normalized, absoluteRoot) ||
          p.isWithin(absoluteRoot, normalized);
    });
  }

  Future<void> _deleteEmptyGeneratedParents(String filePath) async {
    final roots = <String>[
      _absoluteConfiguredPath(config.output.apiDir),
      _absoluteConfiguredPath(config.output.modelsDir),
    ];
    var directory = Directory(p.dirname(filePath));
    while (true) {
      final path = _absoluteConfiguredPath(directory.path);
      final root = roots.where(
        (candidate) => p.equals(candidate, path) || p.isWithin(candidate, path),
      );
      if (root.isEmpty || roots.any((candidate) => p.equals(candidate, path))) {
        return;
      }
      if (!await directory.exists() || !await directory.list().isEmpty) {
        return;
      }
      await directory.delete();
      directory = directory.parent;
    }
  }

  String _portablePath(String path) {
    final absolute = _absoluteConfiguredPath(path);
    final root = _absoluteConfiguredPath(config.workingDirectory);
    if (p.equals(absolute, root) || p.isWithin(root, absolute)) {
      return p.relative(absolute, from: root);
    }
    return absolute;
  }

  String _absoluteManifestPath(String path) {
    return _absoluteConfiguredPath(path);
  }

  String _absoluteConfiguredPath(String path) {
    if (p.isAbsolute(path)) {
      return p.normalize(path);
    }
    return p.normalize(p.join(config.workingDirectory, path));
  }

  Map<String, Object?> _configFingerprint() {
    final mappings = config.generation.mappings;
    return <String, Object?>{
      'output': <String, Object?>{
        'baseDir': p.normalize(config.output.baseDir),
        'apiDir': p.normalize(config.output.apiDir),
        'modelsDir': p.normalize(config.output.modelsDir),
        'includedTags': config.output.includedTags,
        'excludedTags': config.output.excludedTags,
        'includedPaths': config.output.includedPaths,
        'excludedPaths': config.output.excludedPaths,
        'includedOperations': config.output.includedOperations,
        'excludedOperations': config.output.excludedOperations,
        'includedModels': config.output.includedModels,
        'excludedModels': config.output.excludedModels,
        'splitByTags': config.output.splitByTags,
        'extractVersionFromUrl': config.output.extractVersionFromUrl,
        'cleanStaleFiles': config.output.cleanStaleFiles,
      },
      'generation': <String, Object?>{
        'preset': config.generation.preset.name,
        'api': <String, Object?>{
          'enabled': config.generation.api.enabled,
          'useRetrofit': config.generation.api.useRetrofit,
          'cancelTokenSupport': config.generation.api.cancelTokenSupport,
          'responseMetadataMode':
              config.generation.api.responseMetadataMode.name,
          'binaryResponseMode': config.generation.api.binaryResponseMode.name,
          'clientClassName': config.generation.api.client.className,
          'clientFileName': config.generation.api.client.fileName,
          'responseWrapperMode':
              config.generation.api.responseWrapper.mode.name,
          'successDataField':
              config.generation.api.responseWrapper.successDataField,
          'detectStandardEnvelope':
              config.generation.api.responseWrapper.detectStandardEnvelope,
          'externalImport':
              config.generation.api.responseWrapper.externalImport,
          'externalClassName':
              config.generation.api.responseWrapper.externalClassName,
        },
        'models': <String, Object?>{
          'enabled': config.generation.models.enabled,
          'classPrefix': config.generation.models.classPrefix,
          'defaultNonNullableListToEmpty':
              config.generation.models.defaultNonNullableListToEmpty,
          'enumUnknownFallback': config.generation.models.enumUnknownFallback,
          'enumMappings': <String, Object?>{
            for (final enumEntry
                in config.generation.models.enumMappings.entries)
              enumEntry.key: <String, Object?>{
                for (final valueEntry in enumEntry.value.entries)
                  '${valueEntry.key.runtimeType}:${valueEntry.key}':
                      <String, Object?>{
                        'name': valueEntry.value.name,
                        'description': valueEntry.value.description,
                      },
              },
          },
          'jsonSerializable': <String, Object?>{
            'checked': config.generation.models.jsonSerializable.checked,
            'explicitToJson':
                config.generation.models.jsonSerializable.explicitToJson,
            'includeIfNull':
                config.generation.models.jsonSerializable.includeIfNull,
          },
        },
        'mappings': <String, Object?>{
          'models': mappings.models,
          'properties': mappings.properties,
          'parameters': mappings.parameters,
          'operations': mappings.operations,
          'schemas': <String, Object?>{
            for (final entry in mappings.schemas.entries)
              entry.key: <String, Object?>{
                'type': entry.value.dartType,
                'import': entry.value.import,
              },
          },
          'types': <String, Object?>{
            for (final entry in mappings.types.entries)
              entry.key: <String, Object?>{
                'type': entry.value.dartType,
                'import': entry.value.import,
              },
          },
          'imports': mappings.imports,
        },
      },
      'formatting': <String, Object?>{
        'runDartFormat': config.generation.formatting.runDartFormat,
        'runDartFix': config.generation.formatting.runDartFix,
        'runBuildRunner': config.generation.formatting.runBuildRunner,
        'buildRunnerMode': config.generation.formatting.buildRunnerMode.name,
        'deleteConflictingOutputs':
            config.generation.formatting.deleteConflictingOutputs,
      },
    };
  }
}

class _LifecycleHashes {
  const _LifecycleHashes({
    required this.specHash,
    required this.configHash,
    required this.contentHash,
  });

  final String specHash;
  final String configHash;
  final String contentHash;
}

class _ManifestFileEntry {
  const _ManifestFileEntry({required this.path, required this.sha256});

  final String path;
  final String sha256;
}

Future<bool> _fileHasContent(String path, String content) async {
  final file = File(path);
  return await file.exists() && await file.readAsString() == content;
}

Future<void> _atomicWrite(File file, String content) async {
  await file.parent.create(recursive: true);
  final tempFile = File(
    '${file.path}.${pid}_${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  try {
    await tempFile.writeAsString(content, flush: true);
    await tempFile.rename(file.path);
  } finally {
    if (await tempFile.exists()) {
      await tempFile.delete();
    }
  }
}

Future<String> _hashFile(File file) async {
  return sha256.convert(await file.readAsBytes()).toString();
}

String _hashCanonical(Object? value) {
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalize(value))))
      .toString();
}

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList(growable: false)
      ..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalize(value[key]),
    };
  }
  if (value is Iterable) {
    return <Object?>[for (final item in value) _canonicalize(item)];
  }
  return value;
}
