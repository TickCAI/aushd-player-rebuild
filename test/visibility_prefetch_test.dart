import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zerk_play/core/emby/models/emby_item.dart';
import 'package:zerk_play/core/emby/models/media_source.dart';
import 'package:zerk_play/data/scraper/scraper_cache.dart';
import 'package:zerk_play/data/scraper/smart_scraper.dart';
import 'package:zerk_play/data/scraper/visibility_prefetch.dart';
import 'package:zerk_play/data/tmdb_api.dart';

class _MockClient extends http.BaseClient {
  _MockClient(this._handler);
  final Future<http.Response> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _handler(request);
    return http.StreamedResponse(
      Stream.value(utf8.encode(response.body)),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

EmbyItem _bare(String id, String name) => EmbyItem(
      id: id,
      name: name,
      type: 'Movie',
      mediaSources: [
        MediaSourceInfo(id: 's', streams: const [], chapters: const [], path: '/m/$name.2010.mkv'),
      ],
    );

void main() {
  setUp(() async {
    await ScraperCache.instance.clear();
  });

  test('is a no-op with no scraper available', () {
    var applied = 0;
    prefetchVisibleItems(
      [_bare('1', 'Inception')],
      scraper: null,
      onApplied: (_, __) => applied++,
    );
    expect(applied, 0);
  });

  test('applies confident matches to visible items via the callback', () async {
    const body = '''
{"results":[
  {"id":27205,"media_type":"movie","title":"盗梦空间","original_title":"Inception",
   "release_date":"2010-07-16","poster_path":"/inception.jpg","overview":"梦境入侵"}
]}
''';
    final scraper = SmartScraper(
      tmdb: TmdbApi(
        apiKey: 'k',
        client: _MockClient((_) async =>
            http.Response(body, 200, headers: {'content-type': 'application/json'})),
      ),
    );
    final applied = <String>[];
    prefetchVisibleItems(
      [_bare('1', 'Inception.2010.1080p')],
      scraper: scraper,
      onApplied: (before, after) => applied.add(after.id),
    );
    // Allow the unawaited background work to settle.
    for (var i = 0; i < 20 && applied.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(applied, ['1']);
  });

  test('stale results are dropped when the active guard is false', () async {
    const body = '''
{"results":[
  {"id":27205,"media_type":"movie","title":"盗梦空间","original_title":"Inception",
   "release_date":"2010-07-16","poster_path":"/inception.jpg"}
]}
''';
    final scraper = SmartScraper(
      tmdb: TmdbApi(
        apiKey: 'k',
        client: _MockClient((_) async =>
            http.Response(body, 200, headers: {'content-type': 'application/json'})),
      ),
    );
    var applied = 0;
    prefetchVisibleItems(
      [_bare('1', 'Inception.2010.1080p')],
      scraper: scraper,
      isActive: () => false,
      onApplied: (_, __) => applied++,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(applied, 0);
  });
}
