// The example prints its result for the reader to see.
// ignore_for_file: avoid_print

import 'package:stem/stem.dart';

Future<void> main() async {
  final app = await StemWorkflowApp.memory();

  final greet = app.workflow<String, String>(
    'greet',
    (ctx, name) async => ctx.step('normalize-name', () => name.trim()),
  );

  final cleaned = await greet.run(' Ada ');
  print('Hello, $cleaned!');

  await greet.close();
  await app.close();
}
