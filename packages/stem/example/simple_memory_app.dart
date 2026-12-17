// The example prints its result for the reader to see.
// ignore_for_file: avoid_print

import 'package:stem/stem.dart';

Future<void> main() async {
  final app = await StemApp.memory();

  final greet = app.task<String, String>(
    'greet',
    (name) async => 'Hello, $name',
  );

  final greeting = await greet.run(
    'Ada',
    timeout: const Duration(seconds: 5),
  );
  print(greeting);

  await app.close();
}
