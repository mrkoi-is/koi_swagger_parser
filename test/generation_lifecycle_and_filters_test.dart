import 'dart:convert';
import 'dart:io';

import 'package:koi_swagger_parser/koi_swagger_parser.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('generation lifecycle', () {
    test(
      'writes a manifest, skips unchanged work, and detects local edits',
      () async {
        final fixture = await _LifecycleFixture.create();
        addTearDown(fixture.dispose);
        await fixture.writeDocument(includeAdmin: false);

        final first = await fixture.generate();
        expect(first.skippedUnchanged, isFalse);
        expect(first.writtenFiles, isNotEmpty);
        expect(File(first.manifestPath!).existsSync(), isTrue);

        final second = await fixture.generate();
        expect(second.skippedUnchanged, isTrue);
        expect(second.writtenFiles, isEmpty);
        expect(
          second.diagnostics.map((diagnostic) => diagnostic.code),
          contains('lifecycle.unchanged_skipped'),
        );

        final petsApi = File(
          p.join(fixture.outputDir, 'api', 'v1', 'pets_api.dart'),
        );
        await petsApi.writeAsString(
          '${await petsApi.readAsString()}\n// edited\n',
        );

        final repaired = await fixture.generate();
        expect(repaired.skippedUnchanged, isFalse);
        expect(repaired.writtenFiles, contains(p.normalize(petsApi.path)));
        expect(await petsApi.readAsString(), isNot(contains('// edited')));
      },
    );

    test(
      'deletes only stale files that still match their manifest hash',
      () async {
        final fixture = await _LifecycleFixture.create();
        addTearDown(fixture.dispose);
        await fixture.writeDocument(includeAdmin: true);
        await fixture.generate();

        final adminApi = File(
          p.join(fixture.outputDir, 'api', 'v1', 'admin_api.dart'),
        );
        final adminModel = File(
          p.join(
            fixture.outputDir,
            'api_models',
            'result',
            'admin_record.dart',
          ),
        );
        expect(adminApi.existsSync(), isTrue);
        expect(adminModel.existsSync(), isTrue);
        await adminApi.writeAsString(
          '${await adminApi.readAsString()}\n// keep my local edit\n',
        );

        await fixture.writeDocument(includeAdmin: false);
        final result = await fixture.generate();

        expect(adminApi.existsSync(), isTrue);
        expect(adminModel.existsSync(), isFalse);
        expect(result.deletedFiles, contains(p.normalize(adminModel.path)));
        expect(
          result.diagnostics.map((diagnostic) => diagnostic.code),
          contains('lifecycle.stale_file_modified'),
        );
      },
    );

    test('dry-run reports changes without writing files', () async {
      final fixture = await _LifecycleFixture.create();
      addTearDown(fixture.dispose);
      await fixture.writeDocument(includeAdmin: false);

      final result = await fixture.generate(dryRun: true);

      expect(result.writtenFiles, isEmpty);
      expect(result.wouldWriteFiles, isNotEmpty);
      expect(result.generatedFiles, isNotEmpty);
      expect(File(result.manifestPath!).existsSync(), isFalse);
    });
  });

  group('path, operation, and model filters', () {
    test(
      'filters operations and can include an unreferenced component',
      () async {
        final fixture = await _LifecycleFixture.create(
          outputOptions: '''
  included_paths:
    - /api/v1/pets/**
  excluded_operations:
    - getPetSecret
  included_models:
    - Standalone
''',
        );
        addTearDown(fixture.dispose);
        await fixture.writeDocument(
          includeAdmin: true,
          includeSecretOperation: true,
        );

        final result = await fixture.generate();

        expect(result.operationsCount, 1);
        expect(
          result.generatedFiles.any((path) => path.endsWith('standalone.dart')),
          isTrue,
        );
        expect(
          result.generatedFiles.any((path) => path.endsWith('admin_api.dart')),
          isFalse,
        );
      },
    );

    test(
      'rejects excluding a model required by a selected operation',
      () async {
        final fixture = await _LifecycleFixture.create(
          outputOptions: '''
  excluded_models:
    - Pet
''',
        );
        addTearDown(fixture.dispose);
        await fixture.writeDocument(includeAdmin: false);

        await expectLater(
          fixture.generate(),
          throwsA(
            isA<KoiDiagnosticException>().having(
              (error) => error.diagnostics.map((item) => item.code),
              'diagnostic codes',
              contains('filter.required_model_excluded'),
            ),
          ),
        );
      },
    );

    test('models-only mode generates unreferenced component schemas', () async {
      final directory = await Directory.systemTemp.createTemp(
        'koi_swagger_parser_models_only_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final document = File(p.join(directory.path, 'openapi.json'));
      await document.writeAsString(
        jsonEncode(<String, Object?>{
          'openapi': '3.1.0',
          'info': <String, Object?>{'title': 'models', 'version': '1'},
          'paths': <String, Object?>{},
          'components': <String, Object?>{
            'schemas': <String, Object?>{'Standalone': _objectSchema('value')},
          },
        }),
      );
      final output = p.join(directory.path, 'lib', 'src');
      final config = File(p.join(directory.path, 'koi_swagger_parser.yaml'));
      await config.writeAsString('''
input:
  swagger_urls:
    - ${document.path}
output:
  base_dir: $output
  api_dir: ${p.join(output, 'api')}
  models_dir: ${p.join(output, 'models')}
generation:
  api:
    enabled: false
  models:
    enabled: true
formatting:
  run_dart_format: false
''');

      final result = await const KoiSwaggerParser().generate(
        configPath: config.path,
      );

      expect(result.operationsCount, 0);
      expect(result.modelsCount, 1);
      expect(
        result.generatedFiles.any((path) => path.endsWith('standalone.dart')),
        isTrue,
      );
      expect(
        result.generatedFiles.any(
          (path) => path.contains('${p.separator}api${p.separator}'),
        ),
        isFalse,
      );
    });
  });
}

class _LifecycleFixture {
  _LifecycleFixture({
    required this.directory,
    required this.documentPath,
    required this.configPath,
    required this.outputDir,
  });

  final Directory directory;
  final String documentPath;
  final String configPath;
  final String outputDir;

  static Future<_LifecycleFixture> create({String outputOptions = ''}) async {
    final directory = await Directory.systemTemp.createTemp(
      'koi_swagger_parser_lifecycle_',
    );
    final documentPath = p.join(directory.path, 'openapi.json');
    final configPath = p.join(directory.path, 'koi_swagger_parser.yaml');
    final outputDir = p.join(directory.path, 'lib', 'src');
    await File(configPath).writeAsString('''
input:
  swagger_urls:
    - url: $documentPath
      enabled: true
output:
  base_dir: $outputDir
  api_dir: ${p.join(outputDir, 'api')}
  models_dir: ${p.join(outputDir, 'api_models')}
  manifest_path: ${p.join(directory.path, '.generated', 'manifest.json')}
  clean_stale_files: true
  skip_if_unchanged: true
  split_by_tags: true
$outputOptions
generation:
  api:
    enabled: true
    use_retrofit: true
  models:
    enabled: true
    class_prefix: Koi
formatting:
  run_dart_fix: false
  run_dart_format: false
''');
    return _LifecycleFixture(
      directory: directory,
      documentPath: documentPath,
      configPath: configPath,
      outputDir: outputDir,
    );
  }

  Future<void> dispose() => directory.delete(recursive: true);

  Future<GenerationResult> generate({bool dryRun = false}) {
    return const KoiSwaggerParser().generate(
      configPath: configPath,
      workingDirectory: directory.path,
      dryRun: dryRun,
    );
  }

  Future<void> writeDocument({
    required bool includeAdmin,
    bool includeSecretOperation = false,
  }) async {
    final paths = <String, Object?>{
      '/api/v1/pets/{id}': <String, Object?>{
        'get': _operation(
          operationId: 'getPet',
          tag: 'pets',
          schemaName: 'Pet',
        ),
      },
      if (includeSecretOperation)
        '/api/v1/pets/{id}/secret': <String, Object?>{
          'get': _operation(
            operationId: 'getPetSecret',
            tag: 'pets',
            schemaName: 'Pet',
          ),
        },
      if (includeAdmin)
        '/api/v1/admin': <String, Object?>{
          'get': _operation(
            operationId: 'getAdmin',
            tag: 'admin',
            schemaName: 'AdminRecord',
          ),
        },
    };
    final document = <String, Object?>{
      'openapi': '3.1.0',
      'info': <String, Object?>{'title': 'Lifecycle', 'version': '1.0.0'},
      'paths': paths,
      'components': <String, Object?>{
        'schemas': <String, Object?>{
          'Pet': _objectSchema('name'),
          'AdminRecord': _objectSchema('role'),
          'Standalone': _objectSchema('value'),
        },
      },
    };
    await File(documentPath).writeAsString(jsonEncode(document));
  }
}

Map<String, Object?> _operation({
  required String operationId,
  required String tag,
  required String schemaName,
}) {
  return <String, Object?>{
    'operationId': operationId,
    'tags': <String>[tag],
    'responses': <String, Object?>{
      '200': <String, Object?>{
        'description': 'OK',
        'content': <String, Object?>{
          'application/json': <String, Object?>{
            'schema': <String, Object?>{
              r'$ref': '#/components/schemas/$schemaName',
            },
          },
        },
      },
    },
  };
}

Map<String, Object?> _objectSchema(String property) {
  return <String, Object?>{
    'type': 'object',
    'required': <String>[property],
    'properties': <String, Object?>{
      property: <String, Object?>{'type': 'string'},
    },
  };
}
