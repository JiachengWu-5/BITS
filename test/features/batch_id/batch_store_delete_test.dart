import 'dart:io';

import 'package:birdnet_live/features/batch_id/batch_record.dart';
import 'package:birdnet_live/features/batch_id/batch_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  BatchRecord makeRecord(String id) => BatchRecord(
        id: id,
        sourcePath: '/tmp/$id.jpg',
        sourceName: '$id.jpg',
        kind: BatchMediaKind.photo,
        analyzedAt: DateTime.utc(2026, 12, 25, 12, 0),
        topHits: const [],
      );

  group('BatchStore selective delete', () {
    test('removeByIds removes only selected ids and persists across reopen',
        () async {
      final dir = await Directory.systemTemp.createTemp('batch_store_del_test');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/records.json');

      final store = await BatchStore.openFile(file);
      await store.addAll([
        makeRecord('a'),
        makeRecord('b'),
        makeRecord('c'),
        makeRecord('d'),
      ]);

      final removed = await store.removeByIds(['b', 'd']);
      expect(removed, 2);
      expect(store.records.map((r) => r.id).toList(), ['a', 'c']);

      final reopened = await BatchStore.openFile(file);
      expect(reopened.records.map((r) => r.id).toList(), ['a', 'c']);
    });

    test('removeById returns true once and false when missing', () async {
      final dir = await Directory.systemTemp.createTemp('batch_store_del_one');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/records.json');

      final store = await BatchStore.openFile(file);
      await store.addAll([makeRecord('x'), makeRecord('y')]);

      expect(await store.removeById('x'), isTrue);
      expect(await store.removeById('x'), isFalse);
      expect(store.records.map((r) => r.id).toList(), ['y']);
    });

    test('removeByIds handles empty or non-matching ids cleanly', () async {
      final dir = await Directory.systemTemp.createTemp('batch_store_del_noop');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/records.json');

      final store = await BatchStore.openFile(file);
      await store.addAll([makeRecord('keep-1')]);

      expect(await store.removeByIds(const []), 0);
      expect(await store.removeByIds(const ['missing']), 0);
      expect(store.records.map((r) => r.id).toList(), ['keep-1']);
    });
  });
}
