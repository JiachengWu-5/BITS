import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../recording/audio_decoder.dart';
import '../recording/native_audio_decoder.dart';
import 'batch_scan.dart';

typedef BatchAudioWindow = ({int start, Float32List samples});

/// Uses the same audio decoders and resampler as File Analysis. Only a bounded
/// range of a long recording is in memory, even when scanning every second.
class BatchAudioWindows {
  const BatchAudioWindows({
    required this.rate,
    required this.windowSeconds,
    required this.scan,
  });
  final int rate;
  final int windowSeconds;
  final BatchScan scan;

  Stream<BatchAudioWindow> read(String path) async* {
    if (await AudioDecoder.canDecodeDart(path)) {
      final meta = await AudioDecoder.inspectFile(path);
      if (!BatchScan.longAudio(
        meta.totalSamples,
        meta.sampleRate,
        windowSeconds,
      )) {
        // Preserve the original whole-file path for short recordings.
        final audio = (await AudioDecoder.decodeFile(path)).resampleTo(rate);
        for (final start in _starts(audio.totalSamples)) {
          yield (
            start: start,
            samples: audio.readFloat32(start, rate * windowSeconds),
          );
        }
        return;
      }
      final index = meta.format == 'FLAC'
          ? await AudioDecoder.buildFlacSeekIndex(path)
          : null;
      yield* _ranges(
        meta.sampleRate,
        meta.totalSamples,
        (start, count) => AudioDecoder.decodeRange(
          path,
          startSample: start,
          count: count,
          seekIndex: index,
        ),
      );
      return;
    }

    // This is the same temporary mono PCM file used by decodeFile. Read the
    // requested ranges instead of copying the entire file into Dart.
    final pcm = await NativeAudioDecoder.decodeToTempPcmFile(path);
    final file = File(pcm.pcmPath);
    try {
      final reader = await file.open();
      try {
        yield* _ranges(pcm.sampleRate, pcm.totalSamples, (start, count) async {
          await reader.setPosition(start * 2);
          final bytes = await reader.read(count * 2);
          if (bytes.lengthInBytes != count * 2) {
            throw const FormatException('Incomplete PCM range');
          }
          return DecodedAudio(
            samples: Int16List.sublistView(bytes),
            sampleRate: pcm.sampleRate,
          );
        });
      } finally {
        await reader.close();
      }
    } finally {
      try {
        await file.delete();
      } on FileSystemException {
        // The OS may already have reclaimed the temporary file.
      }
    }
  }

  Iterable<int> _starts(int samples) => scan.audioStarts(
    samples: samples,
    rate: rate,
    windowSeconds: windowSeconds,
  );

  Stream<BatchAudioWindow> _ranges(
    int sourceRate,
    int sourceSamples,
    Future<DecodedAudio> Function(int start, int count) read,
  ) async* {
    if (sourceRate <= 0 || sourceSamples <= 0) {
      throw const FormatException('No audio samples');
    }
    final total = (sourceSamples / (sourceRate / rate)).floor();
    final length = rate * windowSeconds;
    DecodedAudio? block;
    var base = 0;
    // Full scans share reads between overlapping windows. Sparse scans avoid
    // reading long gaps. Align reads to whole seconds for resampler phase.
    final sparse =
        scan == BatchScan.quick && total > BatchScan.maxAudioWindows * length;
    final seconds = windowSeconds + (sparse ? 1 : 10);
    for (final start in _starts(total)) {
      if (block == null || start + length > base + block.totalSamples) {
        final firstSecond = start ~/ rate;
        final sourceStart = firstSecond * sourceRate;
        base = firstSecond * rate;
        final count = math.min(
          sourceSamples - sourceStart,
          seconds * sourceRate + 1,
        );
        block = (await read(sourceStart, count)).resampleTo(rate);
      }
      yield (start: start, samples: block.readFloat32(start - base, length));
    }
  }
}
