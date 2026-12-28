import 'package:birdnet_live/features/batch_id/batch_record.dart';

const finch = BatchSpeciesHit(
  scientificName: 'Fringilla coelebs',
  commonNameEn: 'Chaffinch',
  commonNameZh: '苍头燕雀',
  confidence: .85,
);
const tit = BatchSpeciesHit(
  scientificName: 'Parus major',
  commonNameEn: 'Great Tit',
  commonNameZh: '大山雀',
  confidence: .14,
);
const manual = BatchSpeciesHit(
  scientificName: 'Periparus ater',
  commonNameEn: 'Coal Tit',
  commonNameZh: '煤山雀',
  confidence: 0,
  isManual: true,
);
const animal = BatchSpeciesHit(
  scientificName: 'Rana temporaria',
  commonNameEn: 'Common Frog',
  commonNameZh: '林蛙',
  confidence: .89,
  className: 'Amphibia',
);
const first = BatchDetection(
  left: .2,
  top: .1,
  right: .4,
  bottom: .4,
  detectorScore: .87,
  hits: [finch, tit],
  rawHits: [tit, finch],
  qualityScore: 75,
);
const second = BatchDetection(
  left: .6,
  top: .5,
  right: .95,
  bottom: .85,
  detectorScore: .82,
  hits: [finch],
);

BatchRecord photo(
  String id, {
  List<BatchSpeciesHit> hits = const [finch, tit],
  List<BatchDetection> boxes = const [first, second],
  bool session = false,
  String path = '',
  int day = 10,
  BatchMediaKind kind = BatchMediaKind.photo,
}) => BatchRecord(
  id: id,
  sourcePath: path,
  sourceName: '$id.jpg',
  kind: kind,
  analyzedAt: DateTime.utc(2026, 1, day),
  captureTime: DateTime.utc(2025, 12, day),
  latitude: 18.0,
  longitude: -93,
  topHits: hits,
  detections: boxes,
  photoConfirmed: session,
  birdDetected: boxes.isNotEmpty,
);

PhotoReview accept(BatchRecord r, {String note = ''}) =>
    PhotoReviewDraft(r).decision(PhotoReviewStatus.confirmed, note);
