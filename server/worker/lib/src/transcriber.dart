// SPDX-License-Identifier: AGPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'ports.dart';
import 'transcript_alignment.dart';
import 'transcript_timestamps.dart';

const transcriptionMaxBytes = 25000000;

/// The model name of the job contract (`TranscriptionJob.model`); the
/// provider model actually called is [SpeechTranscriber.model].
const transcriptionModel = 'gpt-transcribe';
const transcriptionPricePerMinute = 0.0045;

final _openAiTranscriptions = Uri.parse(
  'https://api.openai.com/v1/audio/transcriptions',
);
final _openRouterTranscriptions = Uri.parse(
  'https://openrouter.ai/api/v1/audio/transcriptions',
);

/// Provider attempts per chunk when the provider (429/502/503, or the
/// network before any byte was sent) says definitively that the request was
/// not processed.
const transcriptionProviderAttempts = 3;

/// Speech models work at 16 kHz; mono MP3 at 32 kbit/s keeps uploads at
/// about 240 KB per minute (15-minute chunks of ~3.6 MB, far below 25 MB).
const transcriptionSampleRate = '16000';
const transcriptionBitrate = '32k';
const transcriptionBytesPerSecond = 32000 / 8;
const _audioInputRestrictions = [
  // Limit decoder threads as well as output encoder/filter threads below.
  // The default otherwise scales each conversion with all host CPU cores.
  '-threads',
  '1',
  '-protocol_whitelist',
  'file,pipe',
  '-format_whitelist',
  // mov covers mp4/m4a/m4v/3gp/3g2; matroska covers mkv/webm.
  'ogg,mp3,wav,mov,aac,matroska,webm,flac,avi,amr',
  // Only sound: without this ffprobe and ffmpeg also start a video decoder
  // to describe the streams, and strangers send the files.
  '-codec_whitelist',
  'aac,aac_latm,ac3,eac3,alac,amrnb,amrwb,flac,mp3,mp3float,opus,vorbis,'
      'pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,'
      'pcm_f32le,pcm_f32be,pcm_u8,pcm_alaw,pcm_mulaw',
];

/// FFmpeg's diagnostics when the input has no audio stream at all, e.g. a
/// silent video or a GIF-style clip. Matched on bounded stderr only.
bool _noAudioStream(String stderr) =>
    stderr.contains('matches no streams') ||
    stderr.contains('does not contain any stream');

/// Transcribes through the provider of [model] (OpenAI or OpenRouter): the
/// same local media pipeline, chunking, retries and paid-uncertainty rules
/// for both; only the request differs.
///
/// Provider failures keep their `openai_*` codes for every provider: they
/// are part of the job contract that installed apps read (any `openai_`
/// code reads "Transcription service unavailable", and the transient ones
/// are shown as still pending).
class SpeechTranscriber
    implements Transcriber, StagedTranscriber, TranscriberIdentity {
  /// The key of [model]'s provider.
  final String apiKey;

  /// The provider model; with [TranscriptionModel.timestamps] the same
  /// request also returns segment and word timestamps (`verbose_json`).
  /// The worker passes its configured model; callers that pass none get
  /// direct OpenAI `gpt-transcribe` for backwards compatibility.
  final TranscriptionModel model;

  /// Optional second pass using the same provider key. Its text never
  /// replaces the primary transcript; only trustworthy matching word times
  /// are retained. A failed timing pass still returns the paid primary text.
  final TranscriptionModel? timingModel;

  @override
  String get transcriptionCacheIdentity =>
      'alignment-v1:${model.provider.name}/${model.name}:'
      '${timingModel?.provider.name ?? "none"}/${timingModel?.name ?? "none"}';
  final String temporaryRoot;
  final String ffmpeg;
  final String ffprobe;
  final Duration processTimeout;
  final bool requireCodecSandbox;
  final http.Client Function() clientFactory;

  /// Backoff wait between provider attempts (test seam).
  final Future<void> Function(Duration) sleep;
  SpeechTranscriber(
    this.apiKey, {
    required this.temporaryRoot,
    this.model = TranscriptionModel.gptTranscribe,
    this.timingModel,
    String? ffmpeg,
    String? ffprobe,
    this.processTimeout = const Duration(minutes: 10),
    this.requireCodecSandbox = false,
    http.Client Function()? clientFactory,
    Future<void> Function(Duration)? sleep,
  }) : sleep = sleep ?? Future<void>.delayed,
       ffmpeg = ffmpeg ?? Platform.environment['FFMPEG_PATH'] ?? 'ffmpeg',
       ffprobe = ffprobe ?? Platform.environment['FFPROBE_PATH'] ?? 'ffprobe',
       clientFactory = clientFactory ?? http.Client.new;

  Future<ProcessResult> _run(
    String executable,
    List<String> arguments,
    Cancellation cancel, {
    bool countOutputBytes = false,
  }) async {
    cancel.check();
    final process = await Process.start(
      executable,
      arguments,
      includeParentEnvironment: false,
      environment: {'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin'},
    );
    var active = true;
    cancel.listen(() {
      if (active) process.kill(ProcessSignal.sigkill);
    });
    final output = countOutputBytes
        ? process.stdout.fold<int>(0, (count, bytes) => count + bytes.length)
        : process.stdout.transform(utf8.decoder).join();
    // Keep at most 4 KiB of diagnostics; only used to classify failures and
    // never logged (it may contain private file names).
    final diagnostics = BytesBuilder(copy: false);
    final error = process.stderr.forEach((chunk) {
      final room = 4096 - diagnostics.length;
      if (room > 0) {
        diagnostics.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
      }
    });
    try {
      final exit = await process.exitCode.timeout(processTimeout);
      final text = await output;
      await error;
      cancel.check();
      if (exit != 0) {
        final stderr = utf8.decode(
          diagnostics.takeBytes(),
          allowMalformed: true,
        );
        throw WorkerFailure(
          _noAudioStream(stderr) ? 'no_audio_track' : 'media_conversion_failed',
        );
      }
      return ProcessResult(process.pid, exit, text, '');
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await output;
      await error;
      throw const WorkerFailure('media_conversion_timeout');
    } finally {
      active = false;
    }
  }

  Future<double> _probeDuration(File input, Cancellation cancel) async {
    if (ffprobe.isNotEmpty) {
      try {
        // Stream types and duration; a little sound may be decoded, no video.
        final probe = await _run(ffprobe, [
          '-v',
          'error',
          ..._audioInputRestrictions,
          '-show_entries',
          'format=duration:stream=codec_type',
          '-of',
          'json',
          input.path,
        ], cancel);
        Object? parsed;
        try {
          parsed = jsonDecode(probe.stdout as String);
        } on FormatException {
          parsed = null;
        }
        if (parsed is Map) {
          final streams = parsed['streams'];
          // A video without any audio stream (silent clip, GIF-style loop)
          // is skipped here: nothing is converted or uploaded.
          if (streams is List &&
              !streams.any((s) => s is Map && s['codec_type'] == 'audio')) {
            throw const WorkerFailure('no_audio_track');
          }
          final format = parsed['format'];
          final raw = format is Map ? format['duration'] : null;
          final duration = raw is String ? double.tryParse(raw) : null;
          if (duration != null && duration.isFinite && duration > 0) {
            return duration;
          }
        }
      } on WorkerFailure catch (e) {
        // ffprobe opens a decoder for every stream and gives up on a video,
        // whose decoders the restrictions refuse. FFmpeg opens only the sound
        // it is asked for; it measures the clip below, or refuses it as well.
        if (e.code != 'media_conversion_failed') rethrow;
      } on ProcessException catch (e) {
        // ENOENT means the optional ffprobe binary is absent. Permission and
        // other execution errors must remain visible, rather than be hidden.
        if (e.errorCode != 2) {
          throw const WorkerFailure('ffprobe_execution_failed');
        }
      }
    }
    // Count decoded PCM samples without retaining them. FFmpeg 6's final
    // progress timestamp can describe the start of its last audio packet and
    // undercount duration; a successful complete decode supplies exact samples.
    final decoded = await _run(
      ffmpeg,
      [
        '-nostdin',
        '-hide_banner',
        '-v',
        'error',
        '-filter_threads',
        '1',
        '-filter_complex_threads',
        '1',
        ..._audioInputRestrictions,
        '-i',
        input.path,
        '-map',
        '0:a:0',
        '-vn',
        '-ac',
        '1',
        '-ar',
        '16000',
        '-c:a',
        'pcm_s16le',
        '-threads',
        '1',
        '-f',
        's16le',
        'pipe:1',
      ],
      cancel,
      countOutputBytes: true,
    );
    final count = decoded.stdout as int;
    if (count == 0 || count.isOdd) {
      throw const WorkerFailure('invalid_audio_duration');
    }
    final duration = count / (16000 * 2);
    if (!duration.isFinite || duration <= 0) {
      throw const WorkerFailure('invalid_audio_duration');
    }
    return duration;
  }

  @override
  Future<TranscriptionResult> transcribe(
    AudioSource audio,
    String? language,
    Cancellation cancel,
    void Function(double, double) estimate,
  ) => transcribeStaged(audio, language, cancel, estimate, (_) async {});

  @override
  Future<TranscriptionResult> transcribeStaged(
    AudioSource audio,
    String? language,
    Cancellation cancel,
    void Function(double, double) estimate,
    Future<void> Function(TranscriptionResult) onPrimaryResult,
  ) async {
    if (apiKey.isEmpty) throw const WorkerFailure('openai_key_missing');
    // Isolation is optional hardening; when requested, never pretend that the
    // current protocol restrictions are an implemented process sandbox.
    if (requireCodecSandbox) {
      throw const WorkerFailure('codec_sandbox_required');
    }
    final root = Directory(temporaryRoot);
    await root.create(recursive: true);
    final directory = await root.createTemp('audio-');
    try {
      final input = File('${directory.path}/source');
      // The media's only in-memory copy is released once it is on disk.
      await input.writeAsBytes(audio.takeBytes(), flush: true);
      final duration = await _probeDuration(input, cancel);
      if (timingModel != null &&
          (timingModel!.provider != model.provider ||
              !timingModel!.timestamps)) {
        throw const WorkerFailure('invalid_timing_model');
      }
      final cost =
          duration /
          60 *
          (model.pricePerMinute + (timingModel?.pricePerMinute ?? 0));
      // Pre-upload gate: automatic-job limits throw here, before conversion
      // or any provider request; the finally block removes the plaintext.
      estimate(duration, cost);
      // The length comes from the file, so its sender chooses it. A longer
      // recording than it claims is refused: the limits and the budget were
      // checked for the claimed length.
      final longest = duration * 1.05 + 30;
      // Audio only (-vn/-sn/-dn: video, subtitles and data are never
      // decoded), mono 16 kHz MP3, 15 min segments well below 25 MB.
      // Metadata is removed.
      await _run(ffmpeg, [
        '-nostdin',
        '-v',
        'error',
        '-filter_threads',
        '1',
        '-filter_complex_threads',
        '1',
        ..._audioInputRestrictions,
        '-i',
        input.path,
        '-map',
        '0:a:0',
        '-map_metadata',
        '-1',
        '-vn',
        '-sn',
        '-dn',
        '-ac',
        '1',
        '-ar',
        transcriptionSampleRate,
        '-c:a',
        'libmp3lame',
        '-threads',
        '1',
        '-b:a',
        transcriptionBitrate,
        '-t',
        longest.toStringAsFixed(3),
        '-f',
        'segment',
        '-segment_time',
        '900',
        '-reset_timestamps',
        '1',
        '${directory.path}/chunk-%06d.mp3',
      ], cancel);
      final chunks =
          (await directory
                .list()
                .where((f) => f is File && f.path.endsWith('.mp3'))
                .cast<File>()
                .toList())
            ..sort((a, b) => a.path.compareTo(b.path));
      if (chunks.isEmpty) throw const WorkerFailure('empty_audio');
      var converted = 0;
      for (final chunk in chunks) {
        final size = await chunk.length();
        if (size > transcriptionMaxBytes) {
          throw const WorkerFailure('audio_chunk_too_large');
        }
        converted += size;
      }
      if (converted / transcriptionBytesPerSecond >= longest - 1) {
        throw const WorkerFailure('invalid_audio_duration');
      }
      final texts = <String>[];
      final stamps = <ChunkTimestamps?>[];
      final durations = <Duration>[];
      // Probe all converted chunks before paid work. Offsets must describe
      // the actual local split, never a secondary model's claimed duration.
      if (timingModel != null) {
        for (final chunk in chunks) {
          durations.add(
            Duration(
              microseconds:
                  ((await _probeDuration(chunk, cancel)) *
                          Duration.microsecondsPerSecond)
                      .round(),
            ),
          );
        }
      }
      for (final chunk in chunks) {
        cancel.check();
        try {
          final answer = await _upload(chunk, language, cancel, model);
          texts.add(answer.text);
          stamps.add(answer.timestamps);
        } on PaidRequestUnknown {
          rethrow;
        } on WorkerFailure catch (e) {
          // Earlier chunks were already charged: a later automatic retry of
          // the whole job would pay for them again, so it is final.
          if (texts.isNotEmpty && e.code != 'cancelled') {
            throw const WorkerFailure('openai_partial_failure');
          }
          rethrow;
        }
      }
      // Finish every primary chunk first: a secondary failure must never
      // trigger a whole-job retry and charge for GPT again.
      if (timingModel case final secondary?) {
        // The engine checkpoints this text in its encrypted result ledger.
        // If checkpointing fails, do not begin another paid request.
        await onPrimaryResult(
          TranscriptionResult(texts.join('\n\n'), duration, cost),
        );
        for (var i = 0; i < chunks.length; i++) {
          cancel.check();
          try {
            final answer = await _uploadOnce(
              chunks[i],
              language,
              cancel,
              secondary,
            );
            stamps[i] = answer.text == null || answer.timestamps == null
                ? null
                : alignTranscriptWords(
                    texts[i],
                    answer.text!,
                    answer.timestamps!,
                    durations[i],
                  );
            if (stamps[i] == null) break;
          } catch (_) {
            // Includes paid uncertainty: do not retry timing or the job.
            // Cancellation still aborts rather than publishing stale work.
            cancel.check();
            stamps[i] = null;
            break;
          }
        }
      }
      return TranscriptionResult(
        texts.join('\n\n'),
        duration,
        cost,
        timing: model.timestamps || timingModel != null
            ? transcriptTimingRecord(texts, stamps, separator: '\n\n')
            : null,
      );
    } finally {
      if (await directory.exists()) await directory.delete(recursive: true);
    }
  }

  /// Uploads one chunk. Retries only answers that prove the request was not
  /// processed (429, 502 and 503 responses, or a connection that never
  /// opened). 500/504 and other 5xx, a timeout or a dropped connection after
  /// sending are paid uncertainty and never retried, so nothing is charged
  /// twice.
  Future<({String text, ChunkTimestamps? timestamps})> _upload(
    File file,
    String? language,
    Cancellation cancel,
    TranscriptionModel selectedModel,
  ) async {
    for (var attempt = 1; ; attempt++) {
      final outcome = await _uploadOnce(file, language, cancel, selectedModel);
      if (outcome.text case final text?) {
        return (text: text, timestamps: outcome.timestamps);
      }
      if (attempt >= transcriptionProviderAttempts) {
        throw WorkerFailure(outcome.failure!);
      }
      var wait = Duration(seconds: 1 << (attempt - 1));
      final retryAfter = outcome.retryAfter;
      if (retryAfter != null && retryAfter > wait) {
        wait = retryAfter > const Duration(seconds: 20)
            ? const Duration(seconds: 20)
            : retryAfter;
      }
      cancel.check();
      await sleep(wait);
      cancel.check();
    }
  }

  Future<
    ({
      String? text,
      ChunkTimestamps? timestamps,
      String? failure,
      Duration? retryAfter,
    })
  >
  _uploadOnce(
    File file,
    String? language,
    Cancellation cancel,
    TranscriptionModel selectedModel,
  ) async {
    final client = clientFactory();
    cancel.listen(client.close);
    try {
      cancel.check();
      final request = switch (selectedModel.provider) {
        TranscriptionProvider.openai => await _openAiRequest(
          file,
          language,
          selectedModel,
        ),
        TranscriptionProvider.openrouter => await _openRouterRequest(
          file,
          language,
          selectedModel,
        ),
      };
      final response = await client
          .send(request)
          .timeout(const Duration(minutes: 5));
      final body = await response.stream.bytesToString().timeout(
        const Duration(minutes: 1),
      );
      cancel.check();
      if (response.statusCode != 200) {
        final code = response.statusCode == 401
            ? 'openai_auth_failed'
            : response.statusCode == 402
            // OpenRouter: the account has no credits left.
            ? 'openai_payment_required'
            : response.statusCode == 429
            ? 'openai_rate_limited'
            : response.statusCode >= 500
            ? 'openai_unavailable'
            : 'openai_rejected';
        // 500/504 (and other 5xx) can arrive after the provider processed
        // and billed the audio, and so can OpenRouter's 408 (its upstream
        // timed out): paid uncertainty, never retried. Only 429 and
        // 502/503 (rejected before processing) are retried.
        if (response.statusCode == 408 ||
            (response.statusCode >= 500 &&
                response.statusCode != 502 &&
                response.statusCode != 503)) {
          throw const PaidRequestUnknown();
        }
        final retryable =
            response.statusCode == 429 ||
            response.statusCode == 502 ||
            response.statusCode == 503;
        if (!retryable) throw WorkerFailure(code);
        final seconds = int.tryParse(
          response.headers['retry-after']?.trim() ?? '',
        );
        return (
          text: null,
          timestamps: null,
          failure: code,
          retryAfter: seconds == null || seconds < 0
              ? null
              : Duration(seconds: seconds),
        );
      }
      final value = jsonDecode(body);
      final text = value is Map ? value['text'] : null;
      if (text is! String || text.trim().isEmpty) {
        throw const WorkerFailure('empty_transcript');
      }
      final trimmed = text.trim();
      ChunkTimestamps? timestamps;
      if (selectedModel.timestamps &&
          value is Map &&
          (selectedModel != timingModel || validAlignmentAnswer(value))) {
        try {
          timestamps = chunkTimestamps(value, trimmed);
        } catch (_) {
          // Unexpected timestamp shapes never cost the paid text.
          timestamps = null;
        }
      }
      return (
        text: trimmed,
        timestamps: timestamps,
        failure: null,
        retryAfter: null,
      );
    } on WorkerFailure {
      rethrow;
    } on SocketException catch (e) {
      cancel.check();
      // Refused connections and failed DNS lookups never reach the provider.
      if (_neverConnected(e)) {
        return (
          text: null,
          timestamps: null,
          failure: 'openai_unreachable',
          retryAfter: null,
        );
      }
      throw const PaidRequestUnknown();
    } catch (_) {
      cancel.check();
      // No blind retry: provider may have completed and charged this request.
      throw const PaidRequestUnknown();
    } finally {
      client.close();
    }
  }

  /// OpenAI: a multipart form with the MP3 chunk.
  Future<http.BaseRequest> _openAiRequest(
    File file,
    String? language,
    TranscriptionModel selectedModel,
  ) async {
    final request = http.MultipartRequest('POST', _openAiTranscriptions)
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..fields['model'] = selectedModel.name;
    if (selectedModel.timestamps) {
      // One request: text plus segment and word times (whisper-1). The
      // multipart form repeats the array field, so the second value is
      // its own part (a plain field part, no file name).
      request.fields['response_format'] = 'verbose_json';
      request.fields['timestamp_granularities[]'] = 'segment';
      request.files.add(
        http.MultipartFile.fromString('timestamp_granularities[]', 'word'),
      );
      if (language != null && language.isNotEmpty) {
        request.fields['language'] = language;
      }
    } else {
      request.fields['response_format'] = 'json';
      if (language != null && language.isNotEmpty) {
        request.fields['languages[]'] = language;
      }
    }
    request.files.add(
      await http.MultipartFile.fromPath(
        'file',
        file.path,
        filename: 'audio.mp3',
      ),
    );
    return request;
  }

  /// OpenRouter: a JSON body with the MP3 chunk in base64 (about 4.8 MB for
  /// a 15-minute chunk). Only the JSON body carries provider preferences:
  /// providers that may keep or train on the audio are excluded
  /// (`data_collection: deny`). The language is sent only when the job
  /// names one; otherwise the model detects it.
  Future<http.BaseRequest> _openRouterRequest(
    File file,
    String? language,
    TranscriptionModel selectedModel,
  ) async {
    final request = http.Request('POST', _openRouterTranscriptions)
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..headers['Content-Type'] = 'application/json';
    request.bodyBytes = utf8.encode(
      jsonEncode({
        'model': selectedModel.name,
        'input_audio': {
          'data': base64Encode(await file.readAsBytes()),
          'format': 'mp3',
        },
        if (language != null && language.isNotEmpty) 'language': language,
        if (selectedModel.timestamps) ...{
          'response_format': 'verbose_json',
          'timestamp_granularities': ['segment', 'word'],
        } else
          'response_format': 'json',
        'provider': {
          'data_collection': 'deny',
          if (selectedModel.zdr) 'zdr': true,
        },
      }),
    );
    return request;
  }

  static bool _neverConnected(SocketException e) {
    const refused = {111, 101, 113}; // ECONNREFUSED, ENETUNREACH, EHOSTUNREACH
    return e.message.contains('Failed host lookup') ||
        refused.contains(e.osError?.errorCode);
  }
}
