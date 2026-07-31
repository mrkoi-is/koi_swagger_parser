/// The impact of a parser or generator diagnostic.
enum DiagnosticSeverity {
  /// Informational context that does not require corrective action.
  info,

  /// A recoverable issue that may require user attention.
  warning,

  /// An issue that prevents the requested operation from completing.
  error,
}

/// A structured issue reported while loading, parsing, or generating code.
class KoiDiagnostic {
  /// Creates a diagnostic with an optional source and logical location.
  const KoiDiagnostic({
    required this.code,
    required this.severity,
    required this.message,
    this.source,
    this.location,
  });

  /// A stable machine-readable identifier for this issue.
  final String code;

  /// The impact of this issue.
  final DiagnosticSeverity severity;

  /// A human-readable English explanation of this issue.
  final String message;

  /// The source document or configuration file associated with this issue.
  final String? source;

  /// A JSON path, reference, or other logical location within [source].
  final String? location;

  /// Formats this diagnostic as one human-readable line.
  String format() {
    final context = <String>[
      if (source != null && source!.isNotEmpty) source!,
      if (location != null && location!.isNotEmpty) location!,
    ].join(' ');
    final suffix = context.isEmpty ? '' : ' ($context)';
    return '[${severity.name}] $code: $message$suffix';
  }

  @override
  String toString() => format();
}

/// Collects diagnostics while a multi-stage operation is in progress.
///
/// This implementation utility is intentionally not exported from the
/// package's primary library.
class KoiDiagnosticBag {
  final List<KoiDiagnostic> _diagnostics = <KoiDiagnostic>[];

  /// An immutable snapshot of all diagnostics added so far.
  List<KoiDiagnostic> get diagnostics =>
      List<KoiDiagnostic>.unmodifiable(_diagnostics);

  /// Whether at least one error diagnostic has been added.
  bool get hasErrors => _diagnostics.any(
    (diagnostic) => diagnostic.severity == DiagnosticSeverity.error,
  );

  /// Adds [diagnostic] to this bag.
  void add(KoiDiagnostic diagnostic) {
    _diagnostics.add(diagnostic);
  }

  /// Adds an informational diagnostic.
  void info(String code, String message, {String? source, String? location}) {
    add(
      KoiDiagnostic(
        code: code,
        severity: DiagnosticSeverity.info,
        message: message,
        source: source,
        location: location,
      ),
    );
  }

  /// Adds a warning diagnostic.
  void warning(
    String code,
    String message, {
    String? source,
    String? location,
  }) {
    add(
      KoiDiagnostic(
        code: code,
        severity: DiagnosticSeverity.warning,
        message: message,
        source: source,
        location: location,
      ),
    );
  }

  /// Adds an error diagnostic.
  void error(String code, String message, {String? source, String? location}) {
    add(
      KoiDiagnostic(
        code: code,
        severity: DiagnosticSeverity.error,
        message: message,
        source: source,
        location: location,
      ),
    );
  }

  /// Throws [KoiDiagnosticException] when this bag contains any errors.
  void throwIfErrors({
    String message = 'OpenAPI pre-generation validation failed.',
  }) {
    if (hasErrors) {
      throw KoiDiagnosticException(message, diagnostics);
    }
  }
}

/// An exception that preserves the structured diagnostics for a failed run.
class KoiDiagnosticException implements Exception {
  /// Creates an exception with a summary [message] and related [diagnostics].
  const KoiDiagnosticException(this.message, this.diagnostics);

  /// A concise summary of the failure.
  final String message;

  /// The diagnostics collected before the operation failed.
  final List<KoiDiagnostic> diagnostics;

  @override
  String toString() {
    final details = diagnostics
        .where((diagnostic) => diagnostic.severity == DiagnosticSeverity.error)
        .map((diagnostic) => diagnostic.format())
        .join('\n');
    return details.isEmpty ? message : '$message\n$details';
  }
}
