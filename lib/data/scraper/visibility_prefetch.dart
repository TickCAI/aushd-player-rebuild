/// Shared visibility-driven scrape used by the home rows, the library grid and
/// the discover centre's library hits.
///
/// Keeping one implementation means the three surfaces can never drift apart:
/// they all filter through [SmartScraper.needsScrape] and all apply results the
/// same way. Scraping stays in the background and errors are swallowed so a
/// network hiccup never interrupts scrolling.
library;

import 'dart:async';

import '../../core/emby/models/emby_item.dart';
import 'smart_scraper.dart';

/// Start a background scrape for the items that just became visible.
///
/// [onApplied] receives the original item and its locally enriched copy; the
/// caller swaps the copy into its own state. [isActive] is checked before each
/// apply so a reload/filter change can abandon stale results (pass `() =>
/// mounted` at minimum).
void prefetchVisibleItems(
  Iterable<EmbyItem> items, {
  required SmartScraper? scraper,
  required void Function(EmbyItem before, EmbyItem after) onApplied,
  bool Function()? isActive,
}) {
  final worker = scraper;
  if (worker == null || !worker.available) return;
  final targets = items.where(worker.needsScrape).toList();
  if (targets.isEmpty) return;
  unawaited(() async {
    await worker.ready;
    for (final item in targets) {
      if (isActive != null && !isActive()) return;
      final result = await worker.scrape(item);
      if (!result.applied) continue;
      if (isActive != null && !isActive()) return;
      onApplied(item, result.item);
    }
  }());
}
