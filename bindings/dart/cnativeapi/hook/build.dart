// Builds the nativeapi core, C ABI included, into the shared library that the
// `@Native` functions in lib/src/bindings_generated.dart resolve against,
// together with this package's own event loop shim (src/, bound in
// lib/src/event_loop.dart).
//
// The source lists mirror core/src/CMakeLists.txt; keep the two in step.

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:logging/logging.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }
    final targetOS = input.config.code.targetOS;
    final core = _locateCore(input.packageRoot);
    final src = core.resolve('src/');

    final platformDir = switch (targetOS) {
      OS.android => 'android',
      OS.iOS => 'ios',
      OS.linux => 'linux',
      OS.macOS => 'macos',
      OS.windows => 'windows',
      _ => throw UnsupportedError('cnativeapi does not support $targetOS'),
    };
    final apple = targetOS == OS.iOS || targetOS == OS.macOS;
    final shim = input.packageRoot.resolve('src/');
    final shimSource = switch (targetOS) {
      OS.macOS => 'event_loop_macos.mm',
      OS.windows => 'event_loop_windows.cpp',
      OS.linux => 'event_loop_linux.cpp',
      _ => 'event_loop_other.cpp',
    };

    final sources = [
      ..._list(src, '', '.cpp'),
      ..._list(src, 'foundation/', '.cpp'),
      ..._list(src, 'capi/', '.cpp'),
      ..._list(src, 'platform/$platformDir/', apple ? '.mm' : '.cpp').where(
        // The WinUI 3 backend is opt-in in core's CMake build and needs the
        // Windows App SDK; the Win32 implementations stand in for it.
        (path) => !RegExp(
          r'(menu_winui3|message_dialog_winui3|window_winui3|winui3_runtime|view_winui3)_windows\.cpp$',
        ).hasMatch(path),
      ),
      shim.resolve(shimSource).toFilePath(),
    ];

    final flags = <String>[];
    final libraries = <String>[];
    final libraryDirectories = <String>[];
    var frameworks = <String>[];
    // On Linux, set when pkg-config failed and the flags come from the last
    // build. Then only an unchanged build can be reused.
    StateError? pkgConfigError;
    switch (targetOS) {
      case OS.macOS:
        flags.addAll(_objectiveCpp);
        // SMAppService is macOS 13+, so link ServiceManagement weakly. With a
        // normal link dyld refuses to load the whole library on macOS 12,
        // even when the app never calls launch-at-login.
        flags.addAll(['-weak_framework', 'ServiceManagement']);
        frameworks = [
          'Cocoa',
          'QuartzCore',
          'Carbon',
          'IOKit',
          'CoreGraphics',
          'ApplicationServices',
        ];
      case OS.iOS:
        flags.addAll(_objectiveCpp);
        frameworks = ['UIKit', 'Foundation', 'CoreGraphics'];
      case OS.linux:
        final pkgConfig = await _linuxPkgConfig(input.outputDirectory);
        pkgConfigError = pkgConfig.error;
        flags.addAll(pkgConfig.cflags);
        // Libraries go after the sources, where --as-needed keeps them.
        for (final flag in pkgConfig.libs) {
          if (flag.startsWith('-l')) {
            libraries.add(flag.substring(2));
          } else if (flag.startsWith('-L')) {
            libraryDirectories.add(flag.substring(2));
          } else {
            flags.add(flag);
          }
        }
        flags.add('-pthread');
      case OS.android:
        libraries.addAll(['log', 'android']);
      case OS.windows:
        flags.addAll(['/EHsc', '/utf-8']);
        libraries.addAll([
          'user32',
          'shell32',
          'ole32',
          'uuid',
          'comctl32',
          'dwmapi',
          'gdiplus',
          'crypt32',
          'advapi32',
          'version',
          'gdi32',
        ]);
    }

    final logger = Logger('')
      ..level = Level.ALL
      ..onRecord.listen((record) => print(record.message));
    final includes = [src.toFilePath(), shim.toFilePath()];

    // The hook runner reruns this hook when PATH, HOME or TMPDIR changes, so
    // a command from another shell reruns it, and a full compile takes about
    // 40 s. The output directory depends only on the build config, and the
    // hook runner does not clear it, so the library of the last build is
    // still there. Reuse it if nothing that the build reads has changed.
    final dependencies = {
      for (final source in sources) Uri.file(source),
      for (final include in includes)
        for (final entity in Directory(include).listSync(recursive: true))
          if (entity is File) entity.uri,
    };
    final linkMode = _linkMode(input.config.code.linkModePreference);
    final library = input.outputDirectory.resolve(
      targetOS.libraryFileName('cnativeapi', linkMode),
    );
    final stamp = File.fromUri(
      input.outputDirectory.resolve('cnativeapi.stamp'),
    );
    final key = await _buildKey(input, dependencies, flags, libraries);
    if (File.fromUri(library).existsSync() &&
        stamp.existsSync() &&
        stamp.readAsStringSync() == key) {
      logger.info('Inputs unchanged, reusing ${library.toFilePath()}');
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: 'cnativeapi.dart',
          file: library,
          linkMode: linkMode,
        ),
      );
      output.dependencies.addAll(dependencies);
      return;
    }
    if (pkgConfigError != null) throw pkgConfigError;
    if (stamp.existsSync()) stamp.deleteSync();

    final builder = CBuilder.library(
      name: 'cnativeapi',
      assetName: 'cnativeapi.dart',
      sources: sources,
      includes: includes,
      frameworks: frameworks,
      libraries: libraries,
      libraryDirectories: libraryDirectories,
      flags: flags,
      language: Language.cpp,
      std: 'c++17',
      // Native assets package this one library; no Gradle CMake target supplies
      // libc++_shared.so. Keep the NDK runtime inside our Android library.
      cppLinkStdLib: targetOS == OS.android ? 'c++_static' : null,
    );
    await builder.run(input: input, output: output, logger: logger);
    stamp.writeAsStringSync(key);
  });
}

/// The link mode that [CBuilder] picks for [preference].
LinkMode _linkMode(LinkModePreference preference) =>
    preference == LinkModePreference.dynamic ||
        preference == LinkModePreference.preferDynamic
    ? DynamicLoadingBundled()
    : StaticLinking();

/// A hash of everything the build reads: the contents of [dependencies] and
/// of the compiled hook (this code and the native_toolchain_c version), the
/// build config, the flags and libraries (pkg-config output on Linux), and
/// the compiler version.
///
/// The compiled hook is in the project's .dart_tool/, so the key uses its
/// contents and not its path. Then a copy of the project at another path
/// reuses the build.
Future<String> _buildKey(
  BuildInput input,
  Set<Uri> dependencies,
  List<String> flags,
  List<String> libraries,
) async {
  final files = [for (final uri in dependencies) uri.toFilePath()]..sort();
  final lines = [
    jsonEncode(input.config.json),
    jsonEncode(flags),
    jsonEncode(libraries),
    await _compilerVersion(input.config.code.cCompiler?.compiler),
    'hook\t${sha256.convert(File.fromUri(Platform.script).readAsBytesSync())}',
    for (final path in files)
      '$path\t${sha256.convert(File(path).readAsBytesSync())}',
  ];
  return sha256.convert(utf8.encode(lines.join('\n'))).toString();
}

/// The `--version` output of [compiler]. MSVC has no such option, so on
/// Windows this is empty; the compiler path in the config names the version.
Future<String> _compilerVersion(Uri? compiler) async {
  if (compiler == null || Platform.isWindows) return '';
  try {
    final result = await Process.run(compiler.toFilePath(), ['--version']);
    return '${result.stdout}';
  } on ProcessException {
    return '';
  }
}

/// Compiles every source as Objective-C++ under ARC. The flags come after the
/// `-x c++` that [Language.cpp] adds, so they win.
const _objectiveCpp = [
  '-x',
  'objective-c++',
  '-fobjc-arc',
  '-DOBJC_OLD_DISPATCH_PROTOTYPES=0',
];

const _linuxPackages = ['gtk+-3.0', 'x11', 'xi'];

/// The core sources: a published package carries a copy in cxx_impl/ (vendored
/// by the release workflow); inside the workspace repository the package
/// builds the checkout's core/ directly.
Uri _locateCore(Uri packageRoot) {
  for (final candidate in [
    packageRoot.resolve('cxx_impl/'),
    packageRoot.resolve('../../../core/'),
  ]) {
    if (File.fromUri(candidate.resolve('src/CMakeLists.txt')).existsSync()) {
      return candidate;
    }
  }
  throw StateError(
    'nativeapi core sources not found next to ${packageRoot.toFilePath()}; '
    'run `git submodule update --init core` in the repository',
  );
}

/// The files directly in [dir] (relative to [src]) ending in [extension],
/// sorted so the build is reproducible.
List<String> _list(Uri src, String dir, String extension) {
  final directory = Directory.fromUri(src.resolve(dir));
  return [
    for (final entity in directory.listSync())
      if (entity is File && entity.path.endsWith(extension)) entity.path,
  ]..sort();
}

/// The pkg-config flags for [_linuxPackages].
class _LinuxPkgConfig {
  _LinuxPkgConfig(this.cflags, this.libs, [this.error]);

  final List<String> cflags;
  final List<String> libs;

  /// Set when pkg-config failed and [cflags] and [libs] come from the last
  /// build.
  final StateError? error;
}

/// The pkg-config flags for [_linuxPackages]. Each success is saved in
/// [outputDirectory]. When pkg-config fails, returns the saved flags with the
/// error, so a cached build can be reused on a machine without the GTK 3, X11
/// and Xi development packages, such as a CI runner that restores the hook
/// cache. A build that has to compile still needs the packages.
Future<_LinuxPkgConfig> _linuxPkgConfig(Uri outputDirectory) async {
  final saved = File.fromUri(outputDirectory.resolve('cnativeapi.pkgconfig'));
  try {
    final pkgConfig = _LinuxPkgConfig(
      await _pkgConfig(['--cflags', ..._linuxPackages]),
      await _pkgConfig(['--libs', ..._linuxPackages]),
    );
    saved.writeAsStringSync(
      jsonEncode({'cflags': pkgConfig.cflags, 'libs': pkgConfig.libs}),
    );
    return pkgConfig;
  } on StateError catch (error) {
    if (!saved.existsSync()) rethrow;
    final Object? json;
    try {
      json = jsonDecode(saved.readAsStringSync());
    } on FormatException {
      throw error;
    }
    if (json is! Map || json['cflags'] is! List || json['libs'] is! List) {
      rethrow;
    }
    return _LinuxPkgConfig(
      [for (final flag in json['cflags'] as List) '$flag'],
      [for (final flag in json['libs'] as List) '$flag'],
      error,
    );
  }
}

Future<List<String>> _pkgConfig(List<String> args) async {
  final ProcessResult result;
  try {
    result = await Process.run('pkg-config', args);
  } on ProcessException catch (error) {
    throw StateError(
      'pkg-config is not installed; install it and the GTK 3, X11 and Xi '
      'development packages.\n${error.message}',
    );
  }
  if (result.exitCode != 0) {
    throw StateError(
      'pkg-config ${args.join(' ')} failed; install the GTK 3, X11 and Xi '
      'development packages.\n${result.stderr}',
    );
  }
  return (result.stdout as String)
      .split(RegExp(r'\s+'))
      .where((flag) => flag.isNotEmpty)
      .toList();
}
