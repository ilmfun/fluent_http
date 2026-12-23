// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:logging/logging.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }
    if (input.config.code.targetOS != OS.windows) {
      return;
    }

    await CBuilder.library(
      name: 'fluent_http_native',
      assetName: 'src/native_winhttp_bindings.dart',
      sources: ['src/winhttp_bridge.cpp'],
      includes: ['src'],
      language: Language.cpp,
      std: 'c++17',
      defines: const {
        'UNICODE': null,
        '_UNICODE': null,
        'NOMINMAX': null,
        'WIN32_LEAN_AND_MEAN': null,
      },
      flags: const ['/EHsc', '/W3'],
      libraries: const ['winhttp'],
    ).run(
      input: input,
      output: output,
      logger: Logger('')
        ..level = Level.WARNING
        ..onRecord.listen((record) {
          print('${record.level.name}: ${record.time}: ${record.message}');
        }),
    );
  });
}
