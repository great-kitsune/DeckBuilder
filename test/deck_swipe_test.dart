import 'package:deck_builder/catalog.dart';
import 'package:deck_builder/deck_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  for (final right in [false, true]) {
    testWidgets('edge swipe opens Sideboard from ${right ? "right" : "left"}', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.reset);
      final c = Catalog(sqlite3.openInMemory());
      addTearDown(c.db.close);
      c.setMetadata('deckSwipeEdge', right ? 'right' : 'left');
      final id = c.createDeck('Swipe');
      await tester.pumpWidget(
        MaterialApp(
          home: DeckEditor(
            c,
            (id: id, name: 'Swipe'),
            revision: 0,
            onCatalogChange: () {},
          ),
        ),
      );
      final start = Offset(right ? 395 : 5, 300);
      final inward = Offset(right ? -150 : 150, 0);
      // Middle, opposite edge, short movements and vertical scrolling stay in the deck.
      for (final drag in [
        (const Offset(200, 300), inward),
        (Offset(right ? 5 : 395, 300), -inward),
        (start, const Offset(0, 100)),
        (start, Offset(right ? -25 : 25, 0)),
      ]) {
        await tester.dragFrom(drag.$1, drag.$2);
        await tester.pumpAndSettle();
        expect(find.byType(DropdownButton<DeckZone>), findsNothing);
      }
      await tester.dragFrom(start, inward);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropdownButton<DeckZone>>(
              find.byType(DropdownButton<DeckZone>),
            )
            .value,
        DeckZone.sideboard,
      );
      expect(find.text('카드 추가 · Swipe'), findsOneWidget);
      await tester.tap(find.byTooltip('덱으로'));
      await tester.pumpAndSettle();
      // Existing buttons continue to select their own zone after a swipe.
      await tester.tap(find.byKey(const ValueKey('add-material')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropdownButton<DeckZone>>(
              find.byType(DropdownButton<DeckZone>),
            )
            .value,
        DeckZone.material,
      );
      await tester.tap(find.byTooltip('덱으로'));
      await tester.pumpAndSettle();
      await tester.dragFrom(start, inward);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropdownButton<DeckZone>>(
              find.byType(DropdownButton<DeckZone>),
            )
            .value,
        DeckZone.material,
      );

      // Outward swipes close the picker from either configured edge.
      await tester.dragFrom(const Offset(200, 300), -inward);
      await tester.pumpAndSettle();
      expect(find.byType(DropdownButton<DeckZone>), findsNothing);
      final handle = find.byKey(const ValueKey('deck-picker-handle'));
      expect(handle, findsOneWidget);
      expect(
        tester.getCenter(handle).dx,
        right ? greaterThan(350) : lessThan(50),
      );
      await tester.tap(handle);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropdownButton<DeckZone>>(
              find.byType(DropdownButton<DeckZone>),
            )
            .value,
        DeckZone.material,
      );
      // Dropdown selection also becomes the most recently used zone.
      tester
          .widget<DropdownButton<DeckZone>>(
            find.byType(DropdownButton<DeckZone>),
          )
          .onChanged!(DeckZone.main);
      await tester.pumpAndSettle();
      expect(c.lastDeckZone, DeckZone.main);
      await tester.dragFrom(const Offset(200, 300), -inward);
      await tester.pumpAndSettle();
      await tester.drag(handle, inward);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DropdownButton<DeckZone>>(
              find.byType(DropdownButton<DeckZone>),
            )
            .value,
        DeckZone.main,
      );
      expect(tester.takeException(), isNull);
    });
  }
}
