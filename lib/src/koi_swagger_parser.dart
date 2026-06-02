import 'dart:io';

import 'config/config.dart';
import 'generator/generator.dart';
import 'ir/ir.dart';
import 'openapi/openapi.dart';

class KoiSwaggerParser {
  const KoiSwaggerParser();

  Future<GenerationResult> generate({
    String? configPath,
    String? workingDirectory,
    bool dryRun = false,
    bool verbose = false,
  }) async {
    final config = await KoiSwaggerConfig.load(
      configPath: configPath,
      workingDirectory: workingDirectory,
    );
    if (config.input.swaggerUrls.isEmpty) {
      throw StateError('没有可用的 OpenAPI 文档源，请检查配置文件的 input.swagger_urls。');
    }

    final loader = OpenApiDocumentLoader();
    final loaded = await loader.load(config.input.swaggerUrls);
    if (verbose) {
      stdout.writeln(
        '[koi_swagger_parser] loaded ${loaded.sources.length} source(s).',
      );
    }

    final parser = OpenApiDocumentParser(config);
    final document = parser.parse(loaded);
    if (verbose) {
      stdout.writeln(
        '[koi_swagger_parser] parsed '
        '${document.operations.length} operation(s), '
        '${document.models.length} model(s).',
      );
    }

    final generator = DartGenerator(config);
    final bundle = generator.generate(document);
    final filePaths = bundle.files
        .map((file) => file.path)
        .toList(growable: false);

    if (!dryRun) {
      for (final file in bundle.files) {
        final ioFile = File(file.path);
        ioFile.parent.createSync(recursive: true);
        ioFile.writeAsStringSync(file.content);
      }

      if (config.generation.formatting.runDartFormat) {
        await _runFormatter(<String>[
          config.output.apiDir,
          config.output.modelsDir,
        ]);
      }
    }

    return GenerationResult(
      configPath: config.configPath,
      sourceDocuments: loaded.sources,
      writtenFiles: filePaths,
      operationsCount: bundle.operationsCount,
      modelsCount: bundle.modelsCount,
      dryRun: dryRun,
    );
  }

  Future<void> _runFormatter(List<String> targets) async {
    final uniqueTargets = targets.toSet().toList(growable: false);
    final result = await Process.run(Platform.resolvedExecutable, <String>[
      'format',
      ...uniqueTargets,
    ]);
    if (result.exitCode != 0) {
      throw ProcessException(
        Platform.resolvedExecutable,
        <String>['format', ...uniqueTargets],
        result.stderr.toString(),
        result.exitCode,
      );
    }
  }
}
