// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'dart:convert';
import 'dart:io';

import 'package:fluent_http/fluent_http.dart';
import 'package:http/http.dart' as http;

Future<void> main() async {
  if (!Platform.isWindows) {
    stderr.writeln('This example runs on Windows.');
    return;
  }

  final client = WinHttpClient.fromConfiguration(
    const WinHttpConfiguration(
      userAgent: 'fluent_http-example/0.1.0',
      enableHttp2: true,
      enableHttp3: true,
    ),
  );

  try {
    final request = http.Request(
      'GET',
      Uri.https('pub.dev', '/api/packages/http'),
    );
    final response = await client.send(request);
    final body = await response.stream.bytesToString();
    final json = jsonDecode(body) as Map<String, dynamic>;
    stdout.writeln('Status:   ${response.statusCode}');
    stdout.writeln('Protocol: ${response.negotiatedProtocol}');
    stdout.writeln('Latest:   ${(json['latest'] as Map?)?['version']}');
  } finally {
    client.close();
  }
}
