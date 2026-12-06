import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/core/lifecycle/exit_cleanup.dart';

void main() {
  test('all steps run when none time out', () async {
    final order = <String>[];
    await runBoundedCleanup(
      [
        (name: 'a', run: () async {
          order.add('a');
        }),
        (name: 'b', run: () async {
          order.add('b');
        }),
      ],
      stepTimeout: const Duration(seconds: 1),
    );
    expect(order, ['a', 'b']);
  });

  test('a hanging step does not block the steps after it', () async {
    final order = <String>[];
    final reports = <String>[];
    await runBoundedCleanup(
      [
        (name: 'hang', run: () => Completer<void>().future),
        (name: 'after', run: () async {
          order.add('after');
        }),
      ],
      stepTimeout: const Duration(milliseconds: 20),
      report: reports.add,
    );
    expect(order, ['after']);
    expect(reports, hasLength(1));
    expect(reports.single, contains('[exit] hang cleanup skipped'));
  });

  test('a throwing step is reported and the remaining steps still run', () async {
    final order = <String>[];
    final reports = <String>[];
    await runBoundedCleanup(
      [
        (name: 'throw', run: () => throw StateError('boom')),
        (name: 'after', run: () async {
          order.add('after');
        }),
      ],
      stepTimeout: const Duration(seconds: 1),
      report: reports.add,
    );
    expect(order, ['after']);
    expect(reports.single, contains('[exit] throw cleanup skipped'));
    expect(reports.single, contains('boom'));
  });
}
