import 'dart:math' as math;

import 'package:birdnet_live/features/batch_id/osea_image_engine.dart';
import 'package:birdnet_live/features/batch_id/region_distribution.dart';
import 'package:birdnet_live/features/batch_id/shared_region.dart';
import 'package:birdnet_live/features/batch_id/visual_geo_prior.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VisualGeoPrior.computeVisualPriorBonuses', () {
    test('computes continuous log bonus, enforces minGeoScore, expands aliases, and falls back to AVONET only when uncovered', () {
      const maxBonus = 6.0;
      const scaleS = 0.005;
      const minScore = 0.003;
      const fallbackBonus = 4.0;
      final denom = math.log(1.0 + 1.0 / scaleS);

      final bonuses = VisualGeoPrior.computeVisualPriorBonuses(
        geoScores: {
          'Turdus mandarinus': 0.96,
          'Turdus merula': 0.0001, // Below minGeoScore, still marks index covered.
          'Old name': 0.50, // Maps via alias to OSEA index 3.
          'Unmapped species': 0.80,
        },
        oseaIndexBySci: {
          'Turdus mandarinus': 0,
          'Turdus merula': 1,
          'New name': 3,
        },
        aliasGroups: {
          'Old name': {'Old name', 'New name'},
          'New name': {'Old name', 'New name'},
        },
        avonetClasses: {1, 2}, // 1 is covered by geo (low score), 2 is uncovered.
        maxGeoBonus: maxBonus,
        geoScoreScale: scaleS,
        minGeoScore: minScore,
        avonetFallbackBonus: fallbackBonus,
      );

      final expectedMandarinus = maxBonus * math.log(1.0 + 0.96 / scaleS) / denom;
      final expectedAlias = maxBonus * math.log(1.0 + 0.50 / scaleS) / denom;

      expect(bonuses[0], closeTo(expectedMandarinus, 1e-9));
      // Index 1 is covered by geomodel with score < minGeoScore, so AVONET fallback must NOT override it.
      expect(bonuses.containsKey(1), isFalse);
      // Index 2 is absent from geomodel, so it receives the AVONET fallback bonus.
      expect(bonuses[2], closeTo(fallbackBonus, 1e-9));
      // Index 3 receives bonus via bidirectional taxonomy alias.
      expect(bonuses[3], closeTo(expectedAlias, 1e-9));
      expect(bonuses, hasLength(3));
    });
  });

  group('OseaImageEngine.topKSoftmax with priorBonuses', () {
    test('uses per-class bonus map and takes precedence over binary priorClasses', () {
      final logits = <double>[1.0, 2.0, 0.5, 1.5];
      final bonusMap = <int, double>{0: 5.5, 2: 2.0};
      final got = OseaImageEngine.topKSoftmax(
        logits,
        4,
        priorClasses: {1, 3},
        priorBonus: 10.0, // Must be ignored when priorBonuses is non-empty.
        priorBonuses: bonusMap,
      );

      final adj = [
        for (var i = 0; i < logits.length; i++) logits[i] + (bonusMap[i] ?? 0.0),
      ];
      final maxV = adj.reduce(math.max);
      final exps = [for (final v in adj) math.exp(v - maxV)];
      final sum = exps.reduce((a, b) => a + b);
      final probs = [for (final e in exps) e / sum];
      final order = List<int>.generate(logits.length, (i) => i)
        ..sort((a, b) => probs[b].compareTo(probs[a]));

      expect(got.length, 4);
      for (var i = 0; i < got.length; i++) {
        expect(got[i].index, order[i]);
        expect(got[i].prob, closeTo(probs[order[i]], 1e-12));
      }
    });
  });

  group('GeoPriorType and region-only seasonal merge', () {
    test('mergeMaxScores takes per-species maximum across seasons and ignores non-finite values', () {
      final merged = VisualGeoPrior.mergeMaxScores([
        {'Larvivora cyane': 0.02, 'Turdus mandarinus': 0.96},
        {'Larvivora cyane': 0.45, 'Turdus mandarinus': 0.91, 'Bad': double.nan},
        {'Zosterops simplex': 0.88, 'Larvivora cyane': 0.12},
      ]);
      expect(merged['Larvivora cyane'], closeTo(0.45, 1e-9));
      expect(merged['Turdus mandarinus'], closeTo(0.96, 1e-9));
      expect(merged['Zosterops simplex'], closeTo(0.88, 1e-9));
      expect(merged.containsKey('Bad'), isFalse);
    });

    test('GeoPriorType exposes spatiotemporal and regionOnly with spatiotemporal default', () {
      expect(GeoPriorType.values, const [
        GeoPriorType.spatiotemporal,
        GeoPriorType.regionOnly,
      ]);
      expect(const RegionSetting().priorType, GeoPriorType.spatiotemporal);
    });

    test('resolveWeek honors valid 1..48 overrides and falls back to date', () {
      final may = DateTime(2026, 5, 10);
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: 19), 19);
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: 1), 1);
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: 48), 48);
      // Out-of-range and null fall back to dateTimeToWeek (May 10 -> week 18).
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: 0), 18);
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: 49), 18);
      expect(VisualGeoPrior.resolveWeek(may, weekOverride: null), 18);

      const base = RegionSetting();
      expect(base.manualWeek, isNull);
      final withWeek = base.copyWith(manualWeek: 24);
      expect(withWeek.manualWeek, 24);
      expect(withWeek.copyWith(clearManualWeek: true).manualWeek, isNull);
    });
  });
}
