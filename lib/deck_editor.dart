import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'catalog.dart';
import 'card_image.dart';
import 'deck_exchange_view.dart';
import 'search_view.dart';

Future<String?> _deckName(
  BuildContext context,
  String title, [
  String initial = '',
]) {
  var name = initial;
  return showDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, redraw) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          decoration: const InputDecoration(labelText: '덱 이름'),
          onChanged: (value) => redraw(() => name = value),
          onFieldSubmitted: (_) {
            if (name.trim().isNotEmpty) Navigator.pop(dialog, name.trim());
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: name.trim().isEmpty
                ? null
                : () => Navigator.pop(dialog, name.trim()),
            child: const Text('저장'),
          ),
        ],
      ),
    ),
  );
}

class DeckList extends StatefulWidget {
  final Catalog catalog;
  final ValueListenable<int> catalogRevision;
  final VoidCallback onCatalogChange;
  const DeckList(
    this.catalog, {
    super.key,
    required this.catalogRevision,
    required this.onCatalogChange,
  });
  @override
  State<DeckList> createState() => _DeckListState();
}

class _DeckListState extends State<DeckList> {
  Future<void> open(DeckInfo deck) async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => ValueListenableBuilder<int>(
          valueListenable: widget.catalogRevision,
          builder: (context, revision, _) => DeckEditor(
            widget.catalog,
            deck,
            revision: revision,
            onCatalogChange: widget.onCatalogChange,
          ),
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> create() async {
    final name = await _deckName(context, '새 Standard 덱');
    if (name == null || !mounted) return;
    try {
      final id = widget.catalog.createDeck(name);
      setState(() {});
      await open((id: id, name: name));
    } catch (e) {
      if (mounted) _showError(context, e);
    }
  }

  Future<void> manage(String action, DeckInfo deck) async {
    final catalog = widget.catalog;
    try {
      switch (action) {
        case '이름 변경':
          final name = await _deckName(context, action, deck.name);
          if (name == null || !mounted) return;
          catalog.renameDeck(deck.id, name);
        case '복제':
          catalog.duplicateDeck(deck);
        case '삭제':
          final yes = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('덱 삭제'),
              content: Text('‘${deck.name}’ 덱을 삭제하시겠습니까?'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('취소'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('삭제'),
                ),
              ],
            ),
          );
          if (yes != true || !mounted) return;
          catalog.deleteDeck(deck.id);
      }
      setState(() {});
    } catch (e) {
      if (mounted) _showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final decks = widget.catalog.decks();
    return Column(
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    final deck = await Navigator.push<DeckInfo>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ImportDeckView(widget.catalog),
                      ),
                    );
                    if (deck != null && mounted) {
                      setState(() {});
                      await open(deck);
                    }
                  },
                  icon: const Icon(Icons.file_open_outlined),
                  label: const Text('레시피 불러오기'),
                ),
                FilledButton.icon(
                  onPressed: create,
                  icon: const Icon(Icons.add),
                  label: const Text('새 덱'),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: decks.isEmpty
              ? const Center(child: Text('저장된 덱이 없습니다.'))
              : ListView.builder(
                  itemCount: decks.length,
                  itemBuilder: (context, i) {
                    final deck = decks[i];
                    return ListTile(
                      leading: const Icon(Icons.style_outlined),
                      title: Text(deck.name),
                      subtitle: const Text('Standard'),
                      onTap: () => open(deck),
                      trailing: PopupMenuButton<String>(
                        tooltip: '덱 관리',
                        onSelected: (action) => manage(action, deck),
                        itemBuilder: (_) => [
                          for (final action in ['이름 변경', '복제', '삭제'])
                            PopupMenuItem(value: action, child: Text(action)),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

void _showError(BuildContext context, Object error) {
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text('덱 편집 실패 · $error')));
}

class DeckEditor extends StatefulWidget {
  final Catalog catalog;
  final DeckInfo deck;
  final int revision;
  final VoidCallback onCatalogChange;
  const DeckEditor(
    this.catalog,
    this.deck, {
    super.key,
    required this.revision,
    required this.onCatalogChange,
  });
  @override
  State<DeckEditor> createState() => _DeckEditorState();
}

class _DeckEditorState extends State<DeckEditor>
    with SingleTickerProviderStateMixin {
  late final AnimationController pickerAnimation;

  @override
  void initState() {
    super.initState();
    zone = widget.catalog.lastDeckZone;
    swipeFromRight = widget.catalog.deckSwipeFromRight;
    pickerAnimation = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
      value: 1,
    );
  }

  bool swipeFromRight = false;
  bool edgeDrag = false, closingPicker = false;
  double dragDistance = 0;

  @override
  void dispose() {
    pickerAnimation.dispose();
    super.dispose();
  }

  Widget swipeToOpen(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragDown: (details) {
            swipeFromRight = widget.catalog.deckSwipeFromRight;
            final x = details.localPosition.dx;
            edgeDrag = swipeFromRight
                ? x >= constraints.maxWidth - 48
                : x <= 48;
            dragDistance = 0;
          },
          onHorizontalDragUpdate: (details) {
            if (!edgeDrag || picking) return;
            dragDistance += details.delta.dx * (swipeFromRight ? -1 : 1);
            if (dragDistance < 48) return;
            edgeDrag = false;
            openPicker();
          },
          onHorizontalDragEnd: (_) => edgeDrag = false,
          onHorizontalDragCancel: () => edgeDrag = false,
          child: child,
        );
      },
    );
  }

  void selectZone(DeckZone selected) {
    widget.catalog.setMetadata('lastDeckZone', selected.name);
    zone = selected;
  }

  void openPicker() {
    if (picking || closingPicker) return;
    setState(() {
      swipeFromRight = widget.catalog.deckSwipeFromRight;
      zone = widget.catalog.lastDeckZone;
      openedSearch = true;
      picking = true;
    });
    pickerAnimation.forward(from: 0);
  }

  Widget pickerHandle() {
    final right = widget.catalog.deckSwipeFromRight;
    return Align(
      alignment: right ? Alignment.centerRight : Alignment.centerLeft,
      child: Tooltip(
        message: '카드 목록 열기 · 안쪽으로 밀기',
        child: Semantics(
          button: true,
          label: '카드 목록 열기',
          child: Material(
            color: Theme.of(context).colorScheme.primaryContainer,
            elevation: 3,
            borderRadius: BorderRadius.horizontal(
              left: right ? const Radius.circular(16) : Radius.zero,
              right: right ? Radius.zero : const Radius.circular(16),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey('deck-picker-handle'),
              onTap: openPicker,
              child: SizedBox(
                width: 48,
                height: 96,
                child: Icon(
                  right ? Icons.chevron_left : Icons.chevron_right,
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget swipeToClose(Widget child) => GestureDetector(
    behavior: HitTestBehavior.translucent,
    onHorizontalDragDown: (_) => dragDistance = 0,
    onHorizontalDragUpdate: (details) {
      if (closingPicker) return;
      dragDistance += details.delta.dx * (swipeFromRight ? 1 : -1);
      if (dragDistance >= 48) closePicker();
    },
    child: child,
  );

  late DeckZone zone;
  bool picking = false, openedSearch = false;

  void change(VoidCallback write) {
    try {
      write();
    } catch (e) {
      _showError(context, e);
    }
    setState(() {});
  }

  Future<void> detail(DeckEntry e) async {
    await Navigator.push(
      context,
      MaterialPageRoute<bool>(
        builder: (_) => CardDetail(
          widget.catalog,
          e.card,
          e.edition.isEmpty ? null : e.edition,
        ),
      ),
    );
    if (!mounted) return;
    widget.onCatalogChange();
    setState(() {});
  }

  Future<void> move(DeckEntry entry, DeckZone target) async {
    int? count = 1;
    if (entry.quantity > 1) {
      var quantity = 1;
      count = await showDialog<int>(
        context: context,
        builder: (ctx) {
          return StatefulBuilder(
            builder: (context, redraw) => AlertDialog(
              title: Text('${target.label}로 이동'),
              content: TextFormField(
                autofocus: true,
                initialValue: '1',
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: '이동 수량 (1–${entry.quantity})',
                ),
                onChanged: (v) => redraw(() => quantity = int.tryParse(v) ?? 0),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('취소'),
                ),
                FilledButton(
                  onPressed: quantity < 1 || quantity > entry.quantity
                      ? null
                      : () => Navigator.pop(ctx, quantity),
                  child: const Text('이동'),
                ),
              ],
            ),
          );
        },
      );
    }
    if (count != null && mounted) {
      change(() => widget.catalog.takeCopies(entry, count!, to: target));
    }
  }

  Future<void> closePicker() async {
    if (closingPicker) return;
    closingPicker = true;
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      await pickerAnimation.reverse().orCancel;
      if (mounted) setState(() => picking = false);
    } on TickerCanceled {
      // The editor was disposed during the closing animation.
    } finally {
      closingPicker = false;
    }
  }

  String amount(DeckZone zone, int quantity, int points) =>
      zone == DeckZone.sideboard ? '$points점' : '$quantity장';

  Widget entryTile(DeckEntry e, DeckCounts counts, bool grid) {
    final copies =
        counts[(e.cost, normalizedName(e.name))] ?? const ZoneCopies();
    final moves = DeckZone.values.where(
      (z) => z != e.zone && e.cost.accepts(z),
    );
    final controls = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '한 장 빼기',
          icon: const Icon(Icons.remove),
          onPressed: () => change(() => widget.catalog.takeCopies(e, 1)),
        ),
        Text(amount(e.zone, e.quantity, e.quantity * e.cost.points)),
        IconButton(
          tooltip: '한 장 더하기',
          icon: const Icon(Icons.add),
          onPressed: e.cost.accepts(e.zone) && copies.allows(e.cost, 1)
              ? () => change(() => widget.catalog.incrementEntry(e))
              : null,
        ),
        PopupMenuButton<DeckZone>(
          tooltip: '구역 이동',
          enabled: moves.isNotEmpty,
          onSelected: (z) => move(e, z),
          itemBuilder: (_) => [
            for (final z in moves)
              PopupMenuItem(value: z, child: Text('${z.label}로 이동')),
          ],
        ),
      ],
    );
    final note = [
      if (e.printing.isNotEmpty)
        e.printing
      else if (e.edition.isNotEmpty)
        e.edition,
      ?e.status,
    ].join(' · ');
    if (!grid) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(e.name),
        subtitle: note.isEmpty ? null : Text(note),
        trailing: controls,
        onTap: () => detail(e),
      );
    }
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => detail(e),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Column(
            children: [
              Expanded(
                child: CatalogThumbnail(
                  widget.catalog,
                  e.card,
                  e.edition.isEmpty ? null : e.edition,
                  spoiler: e.spoiler,
                  revision: widget.revision,
                ),
              ),
              Text(e.name, maxLines: 2, overflow: TextOverflow.ellipsis),
              if (note.isNotEmpty)
                Text(note, maxLines: 1, overflow: TextOverflow.ellipsis),
              FittedBox(fit: BoxFit.scaleDown, child: controls),
            ],
          ),
        ),
      ),
    );
  }

  Widget contents(List<DeckEntry> entries, DeckCounts counts, bool wide) {
    final grid = widget.catalog.thumbnailGrid;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = ((constraints.maxWidth - 24) / 170).floor().clamp(
          1,
          16,
        );
        final slivers = <Widget>[];
        for (final group in DeckZone.values) {
          final cards = entries.where((e) => e.zone == group).toList();
          final total = cards.fold(0, (n, e) => n + e.quantity);
          final points = cards.fold(
            0,
            (n, e) => n + e.quantity * e.cost.points,
          );
          slivers.add(
            SliverToBoxAdapter(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${group.label} · ${amount(group, total, points)}',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        TextButton.icon(
                          icon: const Icon(Icons.add),
                          label: const Text('카드 추가'),
                          key: ValueKey('add-${group.name}'),
                          onPressed: () => setState(() {
                            pickerAnimation.value = 1;
                            swipeFromRight = widget.catalog.deckSwipeFromRight;
                            selectZone(group);
                            openedSearch = true;
                            picking = !wide;
                          }),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                ],
              ),
            ),
          );
          final delegate = SliverChildBuilderDelegate(
            (_, i) => entryTile(cards[i], counts, grid),
            childCount: cards.length,
          );
          slivers.add(
            grid
                ? SliverGrid(
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      mainAxisExtent: 235,
                    ),
                    delegate: delegate,
                  )
                : SliverList(delegate: delegate),
          );
        }
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
              sliver: SliverMainAxisGroup(slivers: slivers),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 840;
    final entries = widget.catalog.deckEntries(widget.deck.id);
    final counts = countCopies(entries);
    final search = Column(
      children: [
        DropdownButton<DeckZone>(
          value: zone,
          onChanged: (v) => setState(() => selectZone(v!)),
          items: [
            for (final z in DeckZone.values)
              DropdownMenuItem(value: z, child: Text('${z.label}에 추가')),
          ],
        ),
        Expanded(
          child: SearchView(
            widget.catalog,
            revision: widget.revision,
            deckCounts: counts,
            requiredCost: DeckCost.values
                .where((cost) => cost.primary == zone)
                .firstOrNull,
            onCatalogChange: widget.onCatalogChange,
            onPick: (card, edition) => change(
              () =>
                  widget.catalog.addToDeck(widget.deck.id, zone, card, edition),
            ),
          ),
        ),
      ],
    );
    final showPicker = !wide && picking;
    return PopScope(
      canPop: !showPicker,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && showPicker) closePicker();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            showPicker ? '카드 추가 · ${widget.deck.name}' : widget.deck.name,
          ),
          actions: [
            if (!showPicker) DeckExportMenu(widget.catalog, widget.deck),
          ],
          leading: showPicker
              ? IconButton(
                  icon: const BackButtonIcon(),
                  tooltip: '덱으로',
                  onPressed: closePicker,
                )
              : null,
        ),
        body: SafeArea(
          top: false,
          child: wide
              ? Row(
                  children: [
                    Expanded(child: search),
                    const VerticalDivider(width: 1),
                    Expanded(child: contents(entries, counts, true)),
                  ],
                )
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    IgnorePointer(
                      ignoring: showPicker,
                      child: ExcludeSemantics(
                        excluding: showPicker,
                        child: swipeToOpen(
                          Stack(
                            fit: StackFit.expand,
                            children: [
                              contents(entries, counts, false),
                              pickerHandle(),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (openedSearch)
                      Offstage(
                        offstage: !showPicker,
                        child: ClipRect(
                          child: SlideTransition(
                            position:
                                Tween<Offset>(
                                      begin: Offset(swipeFromRight ? 1 : -1, 0),
                                      end: Offset.zero,
                                    )
                                    .chain(
                                      CurveTween(curve: Curves.easeOutCubic),
                                    )
                                    .animate(pickerAnimation),
                            child: Material(
                              color: Theme.of(context).colorScheme.surface,
                              child: swipeToClose(search),
                            ),
                          ),
                        ),
                      )
                    else
                      const SizedBox.shrink(),
                  ],
                ),
        ),
      ),
    );
  }
}
