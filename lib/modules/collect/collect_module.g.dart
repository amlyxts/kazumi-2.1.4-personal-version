// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'collect_module.dart';

// **************************************************************************
// TypeAdapterGenerator
// **************************************************************************

class CollectedBangumiAdapter extends TypeAdapter<CollectedBangumi> {
  @override
  final typeId = 3;

  @override
  CollectedBangumi read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return CollectedBangumi(
      fields[0] as BangumiItem,
      fields[1] as DateTime,
      (fields[2] as num).toInt(),
      section: fields[3] == null ? 0 : (fields[3] as num).toInt(),
      bgmAssoc: (fields[4] as Map?)?.cast<String, dynamic>(),
    );
  }

  @override
  void write(BinaryWriter writer, CollectedBangumi obj) {
    writer
      ..writeByte(5)
      ..writeByte(0)
      ..write(obj.bangumiItem)
      ..writeByte(1)
      ..write(obj.time)
      ..writeByte(2)
      ..write(obj.type)
      ..writeByte(3)
      ..write(obj.section)
      ..writeByte(4)
      ..write(obj.bgmAssoc);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CollectedBangumiAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
