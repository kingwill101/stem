// Canvas chain example for documentation.
// ignore_for_file: avoid_print

import 'dart:async';

import 'package:stem/stem.dart';

// #region canvas-chain
Future<void> main() async {
  final app = await StemApp.memory();

  final fetchUser = app.task<Object?, String>(
    'fetch.user',
    (args) async => 'Ada',
  );
  final enrichUser = app.task<String, String>(
    'enrich.user',
    (name) async => '$name Lovelace',
  );
  final sendEmail = app.task<String, Object?>('send.email', (fullName) async {
    print('Sending email to $fullName');
    return null;
  });

  final result = await app
      .chain(fetchUser, null)
      .then(enrichUser)
      .then(sendEmail)
      .run()
      .timeout(const Duration(seconds: 10));

  print('Chain completed with value=${result.value}');

  await app.close();
}

// #endregion canvas-chain
