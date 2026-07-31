import 'dart:io';

import 'config/config.dart';
import 'diagnostic/diagnostic.dart';
import 'generator/generator.dart';
import 'generator/lifecycle.dart';
import 'ir/ir.dart';
import 'openapi/openapi.dart';

/// Generates Dart API clients and models from configured OpenAPI documents.
class KoiSwaggerParser {
  /// Creates a stateless parser and generator facade.
  const KoiSwaggerParser();

  /// Loads configuration, parses OpenAPI inputs, and generates Dart sources.
  ///
  /// [configPath] selects a YAML configuration file. When omitted, the parser
  /// searches [workingDirectory], or the current directory, for a supported
  /// default filename.
  ///
  /// When [dryRun] is `true`, no generated file is written or deleted, and the
  /// proposed changes are returned in the [GenerationResult]. Set [verbose] to
  /// print progress to standard output. Set [buildRunnerWatch] to start
  /// `build_runner watch` after a successful non-dry generation.
  ///
  /// Throws [KoiDiagnosticException] when configuration or OpenAPI validation
  /// reports errors. File, network, formatting, and build failures retain their
  /// underlying exception types.
  Future<GenerationResult> generate({
    String? configPath,
    String? workingDirectory,
    bool dryRun = false,
    bool verbose = false,
    bool buildRunnerWatch = false,
  }) async {
    final config = await KoiSwaggerConfig.load(
      configPath: configPath,
      workingDirectory: workingDirectory,
    );
    if (config.input.swaggerUrls.isEmpty) {
      throw StateError(
        'No OpenAPI document source is available. Check '
        'input.swagger_urls in the configuration file.',
      );
    }

    final loader = OpenApiDocumentLoader();
    final loaded = await loader.load(config.input.swaggerUrls);
    if (verbose) {
      stdout.writeln(
        '[koi_swagger_parser] loaded ${loaded.sources.length} root source(s) '
        'and ${loaded.dependencies.length} referenced source(s).',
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
    final formatting = config.generation.formatting;
    final lifecycle = GenerationLifecycle(config);
    final lifecycleResult = await lifecycle.apply(
      bundle: bundle,
      sourceDocument: loaded.document,
      sources: loaded.sources,
      dependencies: loaded.dependencies,
      dryRun: dryRun,
      postWrite: (changedFiles) async {
        if (changedFiles.isNotEmpty && formatting.runDartFix) {
          await _runFixer(changedFiles);
        }
        if (changedFiles.isNotEmpty && formatting.runDartFormat) {
          await _runFormatter(changedFiles);
        }
        if (formatting.runBuildRunner &&
            formatting.buildRunnerMode == BuildRunnerMode.build) {
          await _runBuildRunner(config, mode: BuildRunnerMode.build);
        }
      },
    );

    final shouldWatch =
        !dryRun &&
        (buildRunnerWatch ||
            (formatting.runBuildRunner &&
                formatting.buildRunnerMode == BuildRunnerMode.watch));
    if (shouldWatch) {
      await _runBuildRunner(config, mode: BuildRunnerMode.watch);
    }

    return GenerationResult(
      configPath: config.configPath,
      sourceDocuments: loaded.sources,
      generatedFiles: lifecycleResult.generatedFiles,
      writtenFiles: lifecycleResult.writtenFiles,
      deletedFiles: lifecycleResult.deletedFiles,
      wouldWriteFiles: lifecycleResult.wouldWriteFiles,
      wouldDeleteFiles: lifecycleResult.wouldDeleteFiles,
      skippedUnchanged: lifecycleResult.skippedUnchanged,
      manifestPath: lifecycleResult.manifestPath,
      operationsCount: bundle.operationsCount,
      modelsCount: bundle.modelsCount,
      dryRun: dryRun,
      dependencyDocuments: document.dependencyDocuments,
      diagnostics: <KoiDiagnostic>[
        ...config.diagnostics,
        ...document.diagnostics,
        ...lifecycleResult.diagnostics,
      ],
    );
  }

  Future<void> _runFormatter(List<String> targets) async {
    final uniqueTargets = targets
        .toSet()
        .where((target) => File(target).existsSync())
        .toList(growable: false);
    if (uniqueTargets.isEmpty) {
      return;
    }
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

  Future<void> _runFixer(List<String> targets) async {
    final uniqueTargets = targets.toSet().where(
      (target) => File(target).existsSync() || Directory(target).existsSync(),
    );
    for (final target in uniqueTargets) {
      final result = await Process.run(Platform.resolvedExecutable, <String>[
        'fix',
        '--apply',
        target,
      ]);
      if (result.exitCode != 0) {
        throw ProcessException(
          Platform.resolvedExecutable,
          <String>['fix', '--apply', target],
          result.stderr.toString(),
          result.exitCode,
        );
      }
    }
  }

  Future<void> _runBuildRunner(
    KoiSwaggerConfig config, {
    required BuildRunnerMode mode,
  }) async {
    final arguments = <String>[
      'run',
      'build_runner',
      mode.name,
      if (config.generation.formatting.deleteConflictingOutputs)
        '--delete-conflicting-outputs',
    ];
    if (mode == BuildRunnerMode.watch) {
      final process = await Process.start(
        Platform.resolvedExecutable,
        arguments,
        workingDirectory: config.workingDirectory,
        mode: ProcessStartMode.inheritStdio,
      );
      final exitCode = await process.exitCode;
      if (exitCode != 0) {
        throw ProcessException(
          Platform.resolvedExecutable,
          arguments,
          'build_runner watch exited with a non-zero status.',
          exitCode,
        );
      }
      return;
    }

    final result = await Process.run(
      Platform.resolvedExecutable,
      arguments,
      workingDirectory: config.workingDirectory,
    );
    if (result.exitCode != 0) {
      throw ProcessException(
        Platform.resolvedExecutable,
        arguments,
        '${result.stdout}\n${result.stderr}',
        result.exitCode,
      );
    }
  }
}
