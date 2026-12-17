import 'package:ormed/migrations.dart';

/// Namespace-scope the lock primary key.
///
/// `stem_locks` was keyed by `key` alone (namespace added later as a
/// plain column), so a row left by one namespace permanently blocked
/// every other namespace acquiring the same key: the INSERT conflicted
/// on the key-only PK and the namespace-filtered SELECT found nothing.
/// Replace the PK with the composite `(namespace, key)`.
///
/// `down()` restores the key-only PK and will fail if duplicate keys
/// exist across namespaces — delete or namespace-qualify those rows
/// first.
class LockNamespaceKeyPrimaryKey extends Migration {
  /// Creates the migration.
  const LockNamespaceKeyPrimaryKey();

  @override
  void up(SchemaBuilder schema) {
    schema
      ..raw('ALTER TABLE stem_locks DROP CONSTRAINT stem_locks_key_pkey')
      ..raw('ALTER TABLE stem_locks ADD PRIMARY KEY (namespace, key)');
  }

  @override
  void down(SchemaBuilder schema) {
    schema
      ..raw('ALTER TABLE stem_locks DROP CONSTRAINT stem_locks_pkey')
      ..raw('ALTER TABLE stem_locks ADD PRIMARY KEY (key)');
  }
}
