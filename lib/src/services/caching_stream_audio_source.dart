import 'dart:async';
import 'dart:io';

// ignore_for_file: experimental_member_use
import 'package:just_audio/just_audio.dart';

import 'cache_service.dart';
import 'storage_service.dart';

class CachingStreamAudioSource extends StreamAudioSource {
  CachingStreamAudioSource({
    required this.uri,
    required this.hash,
  });

  final Uri uri;
  final String hash;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final resolvedStart = start ?? 0;
    final client = HttpClient();
    final request = await client.getUrl(uri);

    // Some servers (e.g. Kikoeru with enableGzip enabled) compress .opus
    // responses because they are served as application/octet-stream. That
    // turns the response into chunked transfer without Content-Length, which
    // makes Ogg/Opus unseekable in ExoPlayer. Opt out of compression here.
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

    if (resolvedStart != 0 || end != null) {
      final endInclusive = end != null ? end - 1 : null;
      final rangeHeader = endInclusive != null
          ? 'bytes=$resolvedStart-$endInclusive'
          : 'bytes=$resolvedStart-';
      request.headers.set(HttpHeaders.rangeHeader, rangeHeader);
    }

    // 如果配置了服务器cookie，则添加Cookie字段
    final cookieHeaders = StorageService.serverCookieHeaders;
    if (cookieHeaders.containsKey('Cookie')) {
      request.headers.add(HttpHeaders.cookieHeader, cookieHeaders['Cookie']!);
    }

    final response = await request.close();

    if (response.statusCode >= 400) {
      client.close(force: true);
      throw HttpException(
        'Failed to load audio (status: ${response.statusCode})',
        uri: uri,
      );
    }

    var totalLength = _parseSourceLength(response.headers, resolvedStart);
    if (totalLength == null) {
      // Fall back to a HEAD request for servers that omit Content-Length or
      // Content-Range on the streaming response.
      totalLength = await _probeSourceLength();
    }
    final responseLength = response.contentLength >= 0
        ? response.contentLength
        : (totalLength != null ? totalLength - resolvedStart : null);
    final contentType = response.headers.contentType?.toString();

    final controller = StreamController<List<int>>();
    final tempFile = await CacheService.prepareAudioCacheTempFile(hash);
    final existingLength = await tempFile.length();

    // 非顺序请求时，仅做透传，不写入缓存
    if (resolvedStart != existingLength) {
      () async {
        try {
          await for (final chunk in response) {
            controller.add(chunk);
          }
          await controller.close();
        } catch (error, stackTrace) {
          controller.addError(error, stackTrace);
          await controller.close();
        } finally {
          client.close();
        }
      }();

      return StreamAudioResponse(
        sourceLength: totalLength,
        contentLength: responseLength,
        offset: resolvedStart,
        stream: controller.stream,
        contentType: contentType ?? 'application/octet-stream',
      );
    }

    final raf = await tempFile.open(mode: FileMode.writeOnlyAppend);
    int bytesWritten = 0;

    () async {
      try {
        await for (final chunk in response) {
          bytesWritten += chunk.length;
          controller.add(chunk);
          await raf.writeFrom(chunk);
        }
        await raf.flush();
        await raf.close();
        await controller.close();

        if (totalLength != null) {
          final finalized = await CacheService.finalizeAudioCacheFile(
            hash,
            expectedSize: totalLength,
          );
          if (!finalized) {
            await CacheService.resetAudioCachePartial(hash);
          }
        } else if (resolvedStart == 0) {
          // Preserve the previous fallback: if the server never reported a
          // total length, finalize from the number of bytes actually written.
          await CacheService.finalizeAudioCacheFile(
            hash,
            expectedSize: existingLength + bytesWritten,
          );
        }
      } catch (error, stackTrace) {
        await raf.close();
        await CacheService.resetAudioCachePartial(hash);
        controller.addError(error, stackTrace);
        await controller.close();
      } finally {
        client.close();
      }
    }();

    return StreamAudioResponse(
      sourceLength: totalLength,
      contentLength: responseLength,
      offset: resolvedStart,
      stream: controller.stream,
      contentType: contentType ?? 'application/octet-stream',
    );
  }

  Future<int?> _probeSourceLength() async {
    final client = HttpClient();
    try {
      final request = await client.headUrl(uri);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final cookieHeaders = StorageService.serverCookieHeaders;
      if (cookieHeaders.containsKey('Cookie')) {
        request.headers.add(HttpHeaders.cookieHeader, cookieHeaders['Cookie']!);
      }
      final response = await request.close();
      await response.drain<void>();
      if (response.statusCode >= 400) return null;

      final contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      if (contentRange != null) {
        final match = RegExp(r'bytes \d+-\d+/(\d+)').firstMatch(contentRange);
        if (match != null) {
          return int.tryParse(match.group(1)!);
        }
      }

      final length = response.contentLength;
      return length >= 0 ? length : null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  int? _parseSourceLength(HttpHeaders headers, int start) {
    final contentRange = headers.value(HttpHeaders.contentRangeHeader);
    if (contentRange != null) {
      final match = RegExp(r'bytes \d+-\d+/(\d+)').firstMatch(contentRange);
      if (match != null) {
        return int.tryParse(match.group(1)!);
      }
    }

    final length = headers.contentLength;
    if (length != -1 && start == 0) {
      return length;
    }
    return null;
  }
}
