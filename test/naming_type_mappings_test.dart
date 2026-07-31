import 'dart:io';

import 'package:koi_swagger_parser/koi_swagger_parser.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('naming and type mappings', () {
    test(
      '应用 model/property/parameter/operation/schema/type/import 映射',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'koi_swagger_parser_all_mappings_',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final spec = File(p.join(tempDir.path, 'openapi.json'));
        await spec.writeAsString(r'''
{
  "openapi": "3.1.0",
  "info": {"title": "mappings", "version": "1"},
  "paths": {
    "/api/v1/pets/{pet_id}": {
      "get": {
        "tags": ["pets"],
        "operationId": "get_pet",
        "parameters": [
          {
            "name": "pet_id",
            "in": "path",
            "required": true,
            "schema": {"type": "integer"}
          },
          {
            "name": "include_details",
            "in": "query",
            "schema": {"type": "boolean"}
          }
        ],
        "responses": {
          "200": {
            "description": "pet",
            "content": {
              "application/json": {
                "schema": {"$ref": "#/components/schemas/Pet"}
              }
            }
          }
        }
      }
    }
  },
  "components": {
    "schemas": {
      "Pet": {
        "type": "object",
        "required": ["pet_id", "price", "trace_id"],
        "properties": {
          "pet_id": {"type": "integer"},
          "price": {"$ref": "#/components/schemas/Money"},
          "trace_id": {"type": "string", "format": "uuid"}
        }
      },
      "Money": {
        "type": "object",
        "required": ["amount"],
        "properties": {
          "amount": {"type": "number"}
        }
      }
    }
  }
}
''');
        final outputDir = p.join(tempDir.path, 'lib', 'src');
        final config = File(p.join(tempDir.path, 'koi_swagger_parser.yaml'));
        await config.writeAsString('''
input:
  swagger_urls:
    - url: ${spec.path}
output:
  base_dir: $outputDir
  api_dir: ${p.join(outputDir, 'api')}
  models_dir: ${p.join(outputDir, 'models')}
generation:
  mappings:
    models:
      Pet: Creature
    properties:
      Pet:
        pet_id: identifier
    parameters:
      get_pet:
        pet_id: identifier
        include_details: withDetails
    operations:
      get_pet: fetchCreature
    schemas:
      Money:
        type: ExternalMoney
        import: package:mapping_sample/external_types.dart
    types:
      "string:uuid":
        type: UuidValue
        import: package:mapping_sample/external_types.dart
    imports:
      UuidValue: package:mapping_sample/external_types.dart
  api:
    response_wrapper:
      mode: passthrough
  models:
    class_prefix: Koi
formatting:
  run_dart_format: false
''');

        final result = await const KoiSwaggerParser().generate(
          configPath: config.path,
        );

        final model = File(
          p.join(outputDir, 'models', 'result', 'creature.dart'),
        ).readAsStringSync();
        expect(model, contains('class KoiCreature'));
        expect(model, contains('required int identifier'));
        expect(model, contains('required ExternalMoney price'));
        expect(model, contains('required UuidValue traceId'));
        expect(
          model,
          contains("import 'package:mapping_sample/external_types.dart';"),
        );
        expect(
          result.writtenFiles.any((path) => path.endsWith('money.dart')),
          isFalse,
        );

        final api = File(
          p.join(outputDir, 'api', 'v1', 'pets_api.dart'),
        ).readAsStringSync();
        expect(api, contains('Future<KoiCreature> fetchCreature'));
        expect(api, contains("@Path('pet_id') required int identifier"));
        expect(api, contains("@Query('include_details') bool? withDetails"));
      },
    );

    test('显式映射目标冲突在加载配置时拒绝', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'koi_swagger_parser_mapping_collision_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final spec = File(p.join(tempDir.path, 'openapi.json'));
      await spec.writeAsString(
        '{"openapi":"3.1.0","info":{"title":"x","version":"1"},'
        '"paths":{"/x":{"get":{"responses":{"204":{"description":"ok"}}}}}}',
      );
      final config = File(p.join(tempDir.path, 'koi_swagger_parser.yaml'));
      await config.writeAsString('''
input:
  swagger_urls:
    - url: ${spec.path}
generation:
  mappings:
    operations:
      first: duplicateName
      second: duplicateName
''');

      expect(
        () => KoiSwaggerConfig.load(configPath: config.path),
        throwsA(
          isA<KoiDiagnosticException>().having(
            (error) => error.diagnostics.map((item) => item.code),
            'codes',
            contains('config.mapping_target_collision'),
          ),
        ),
      );
    });
  });
}
