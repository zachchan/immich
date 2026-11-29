import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/util/datetime_clamp_type.dart';
import 'package:immich_mobile/data/db/util/defaults_mixin.dart';

class ResumableUploadEntity extends Table with DriftDefaultsMixin {
  const ResumableUploadEntity();

  TextColumn get localAssetId => text()();

  TextColumn get uploadId => text().nullable()();

  TextColumn get checksum => text()();

  IntColumn get fileSize => integer()();

  IntColumn get uploadedBytes => integer().withDefault(const Constant(0))();

  IntColumn get chunkSize => integer()();

  TextColumn get filename => text()();

  TextColumn get deviceAssetId => text()();

  TextColumn get deviceId => text()();

  DateTimeColumn get fileCreatedAt => customType(clampedDateTime)();

  DateTimeColumn get fileModifiedAt => customType(clampedDateTime)();

  BoolColumn get isFavorite => boolean().withDefault(const Constant(false))();

  TextColumn get livePhotoVideoId => text().nullable()();

  TextColumn get iCloudId => text().nullable()();

  DateTimeColumn get updatedAt => customType(clampedDateTime).nullable()();

  @override
  Set<Column> get primaryKey => {localAssetId};
}
