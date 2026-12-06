import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'first_aid_layout.dart';
import 'tccc_model.dart';
import 'tccc_store.dart';
import 'tccc_details.dart';
import 'tccc_export.dart';

class TcccCardsScreen extends StatefulWidget {
  const TcccCardsScreen({super.key, required this.store});
  final TcccStore store;
  @override
  State<TcccCardsScreen> createState() => _TcccCardsScreenState();
}

class _TcccCardsScreenState extends State<TcccCardsScreen> {
  late Future<TcccListing> _records = widget.store.list();
  String? _selectedId;
  void _refresh() {
    final updated = widget.store.list();
    setState(() {
      _records = updated;
    });
  }
  Future<void> _open(TcccRecord? record) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => TcccEditor(store: widget.store, record: record, exporter: (r) => exportTcccPdf(r, diagnostics: widget.store.diagnostics)),
      ),
    );
    if (mounted) _refresh();
  }

  Future<void> _delete(TcccRecord r) async {
    if (await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Delete card?'),
            content: const Text(
              'This removes the saved card from this device.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Delete'),
              ),
            ],
          ),
        ) !=
        true) {
      return;
    }
    try {
      await widget.store.delete(r.id);
      if (mounted) {
        _refresh();
        _message(context, 'Card deleted');
      }
    } catch (_) {
      if (mounted) _message(context, "Couldn't delete the card. Try again.");
    }
  }

  Widget _recordCard(TcccRecord r, {bool split = false, bool selected = false}) => Card(
    child: ListTile(
      key: ValueKey('tccc-record-${r.id}'),
      selected: selected,
      title: Text(r.title),
      subtitle: Text(
        '${r.marks.length} injury marks · ${r.updated.substring(0, 10)}',
      ),
      onTap: split ? () => setState(() => _selectedId = r.id) : () => _open(r),
      trailing: IconButton(
        tooltip: 'Delete card',
        onPressed: () => _delete(r),
        icon: const Icon(Icons.delete_outline),
      ),
    ),
  );

  Widget _preview(TcccRecord record) {
    final type = Theme.of(context).textTheme;
    final info = [
      for (final field in tcccGroups['Patient & evacuation']!)
        if (!field.flag && field.key != 'name' && record.value(field.key).trim().isNotEmpty)
          (field.label, record.value(field.key)),
    ];
    return ListView(
      key: ValueKey('tccc-preview-${record.id}'),
      primary: false,
      children: [
        Text(record.title, style: type.headlineMedium),
        const SizedBox(height: 8),
        Text('Updated ${record.updated.substring(0, 10)} · ${record.marks.length} injury marks'),
        const Divider(height: 32),
        for (final (label, value) in info)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: type.labelLarge),
              SelectableText(value, style: type.bodyLarge),
            ]),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            key: const ValueKey('tccc-open-selected'),
            icon: const Icon(Icons.edit_outlined),
            label: const Text('Open card'),
            onPressed: () => _open(record),
          ),
        ),
      ],
    );
  }

  Widget _recordsList(bool split) => FutureBuilder<TcccListing>(
    future: _records,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text("Couldn't read the cards. No records were changed."),
              TextButton(onPressed: _refresh, child: const Text('Retry')),
            ],
          ),
        );
      }
      if (!snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      final listing = snapshot.data!;
      final messages = <Widget>[
        if (listing.issues.isNotEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.warning_amber_outlined),
                  Text(
                    "${listing.issues.length} ${listing.issues.length == 1 ? 'card could' : 'cards could'} not be read. Their files were kept.",
                    key: const ValueKey('tccc-read-warning'),
                  ),
                  TextButton(
                    onPressed: _refresh,
                    child: const Text('Retry unreadable cards'),
                  ),
                ],
              ),
            ),
          ),
        if (listing.isEmpty && listing.issues.isEmpty)
          const Text(
            'No cards yet. Start with an injury location; patient details can be added later.',
          ),
      ];
      if (split) {
        if (listing.isEmpty) return ListView(children: messages);
        final selected = listing.firstWhere((r) => r.id == _selectedId, orElse: () => listing.first);
        return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(flex: 2, child: ListView.builder(
            primary: false,
            padding: const EdgeInsets.only(bottom: 24),
            itemCount: messages.length + listing.length,
            itemBuilder: (context, i) {
              if (i < messages.length) return messages[i];
              final record = listing[i - messages.length];
              return _recordCard(record, split: true, selected: record.id == selected.id);
            },
          )),
          const VerticalDivider(width: 40),
          Expanded(flex: 3, child: _preview(selected)),
        ]);
      }
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
        children: [_storageNote, ...messages, for (final record in listing) _recordCard(record)],
      );
    },
  );

  static const _storageNote = Padding(
    padding: EdgeInsets.only(bottom: 16),
    child: Text(
      'Saved in Cache on this device. Cards are not included in notebook sharing or sync. Export a PDF only when you choose.',
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('TCCC cards')),
    body: FirstAidFrame(builder: (context, split) {
      if (!split) {
        return Scaffold(
          body: _recordsList(false),
          floatingActionButton: FloatingActionButton.extended(
            key: const ValueKey('tccc-new'),
            onPressed: () => _open(null),
            icon: const Icon(Icons.add),
            label: const Text('New card'),
          ),
        );
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text('Saved cards', style: Theme.of(context).textTheme.headlineMedium),
          FilledButton.icon(
            key: const ValueKey('tccc-new'),
            onPressed: () => _open(null),
            icon: const Icon(Icons.add),
            label: const Text('New card'),
          ),
        ]),
        const SizedBox(height: 12),
        _storageNote,
        Expanded(child: _recordsList(true)),
      ]);
    }),
  );
}

void _message(BuildContext context, String text) =>
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));

class TcccEditor extends StatefulWidget {
  const TcccEditor({
    super.key,
    required this.store,
    this.record,
    this.exporter = exportTcccPdf,
  });
  final TcccStore store;
  final TcccRecord? record;
  final Future<bool> Function(TcccRecord) exporter;
  @override
  State<TcccEditor> createState() => _TcccEditorState();
}

class _TcccEditorState extends State<TcccEditor> {
  late TcccRecord _record = widget.record?.copy() ?? TcccRecord.empty();
  late String _saved = jsonEncode(_record.toJson());
  bool _exists = false,
      _busy = false,
      _exit = false,
      _allMechanisms = false,
      _tqOpen = false;
  String _side = 'front';
  TcccMark? _selected;
  final _transform = TransformationController();
  final _type = TextEditingController(),
      _time = TextEditingController(),
      _other = TextEditingController();
  Size _mapSize = Size.zero;
  Rect _bodyRect = Rect.zero;
  String? _tqConflict, _tqWarning;
  bool get _dirty =>
      _tqConflict != null || jsonEncode(_record.toJson()) != _saved;
  @override
  void initState() {
    super.initState();
    _exists = widget.record != null;
  }

  @override
  void dispose() {
    _transform.dispose();
    _type.dispose();
    _time.dispose();
    _other.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});
  void _select(TcccMark mark) {
    if (_pendingConflict()) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _selected = mark;
      _tqOpen = mark.tqLimb != null;
      _allMechanisms = false;
      _type.text = _record.tqType(mark);
      _time.text = _record.tqTime(mark);
      _other.text = mark.other;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final point = Offset(
        _bodyRect.left + mark.x * _bodyRect.width,
        _bodyRect.top + mark.y * _bodyRect.height,
      );
      _transform.value = Matrix4.identity()
        ..translateByDouble(
          _mapSize.width / 2 - point.dx * 2,
          _mapSize.height / 2 - point.dy * 2,
          0,
          1,
        )
        ..scaleByDouble(2, 2, 1, 1);
    });
  }

  void _tap(Offset p) {
    if (_busy || !_bodyRect.contains(p) || _pendingConflict()) return;
    for (final mark in _record.marks.where((m) => m.side == _side)) {
      if ((Offset(
                    _bodyRect.left + mark.x * _bodyRect.width,
                    _bodyRect.top + mark.y * _bodyRect.height,
                  ) -
                  p)
              .distance <=
          30 / _transform.value.getMaxScaleOnAxis()) {
        _select(mark);
        return;
      }
    }
    final mark = TcccMark(
      id: tcccId(),
      side: _side,
      x: (p.dx - _bodyRect.left) / _bodyRect.width,
      y: (p.dy - _bodyRect.top) / _bodyRect.height,
    );
    _record.marks.add(mark);
    _select(mark);
  }

  void _updateTq() {
    final mark = _selected;
    if (mark == null || mark.tqLimb == null) return;
    _tryTq(mark, mark.tqLimb!);
  }

  void _tryTq(TcccMark mark, String limb) {
    try {
      final warning = _record.setTq(
        mark,
        limb: limb,
        type: _type.text,
        time: _time.text,
      );
      setState(() {
        _tqConflict = null;
        _tqWarning = warning;
      });
    } on TcccTqConflict catch (e) {
      setState(() => _tqConflict = e.message);
      _message(context, e.message);
    }
  }

  bool _pendingConflict() {
    if (_tqConflict == null) return false;
    _message(
      context,
      'Resolve tourniquet details or use recorded details before continuing.',
    );
    return true;
  }

  Future<void> _save() async {
    if (_pendingConflict()) return;
    if (_busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _busy = true);
    try {
      await widget.store.save(_record);
      if (!mounted) return;
      setState(() {
        _saved = jsonEncode(_record.toJson());
        _exists = true;
        _selected = null;
      });
      _message(context, 'Card saved');
    } catch (_) {
      if (mounted) {
        _message(
          context,
          "Couldn't save the card. Your edits are still here; try again.",
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _back() async {
    if (_busy) return;
    if (_dirty &&
        await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('Discard unsaved changes?'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Keep editing'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Discard'),
                  ),
                ],
              ),
            ) !=
            true) {
      return;
    }
    if (!mounted) return;
    setState(() => _exit = true);
    Navigator.pop(context);
  }

  Future<void> _details({String? group}) async {
    if (_pendingConflict()) return;
    if (_busy) return;
    final result = await Navigator.of(context).push<TcccRecord>(
      MaterialPageRoute(
        builder: (_) => TcccDetailsScreen(record: _record, openGroup: group),
      ),
    );
    if (result != null && mounted) {
      setState(() {
        _record = result;
        _selected = null;
      });
    }
  }

  Future<void> _export() async {
    if (_pendingConflict()) return;
    if (_busy) return;
    final agreed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Export two-sided PDF?'),
        content: const Text(
          'The PDF contains the details recorded on this card, including patient information. Choose where to save it next.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Export PDF'),
          ),
        ],
      ),
    );
    if (agreed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final saved = await widget.exporter(_record.copy());
      if (mounted) {
        _message(context, saved ? 'PDF exported' : 'Export canceled');
      }
    } on TcccExportException catch (e) {
      if (mounted) _message(context, e.message);
    } catch (_) {
      if (mounted) {
        _message(context, "Couldn't export the PDF. The card is unchanged.");
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _saveButton() => SizedBox(
    width: double.infinity,
    height: 50,
    child: FilledButton(
      key: const ValueKey('tccc-save'),
      onPressed: _busy ? null : _save,
      child: Text(_busy ? 'Saving…' : 'Save card'),
    ),
  );
  Widget _map() => LayoutBuilder(
    builder: (context, box) {
      _mapSize = box.biggest;
      final fit = applyBoxFit(
        BoxFit.contain,
        _side == 'front' ? const Size(314, 694) : const Size(315, 699),
        box.biggest,
      );
      _bodyRect = Alignment.center.inscribe(
        fit.destination,
        Offset.zero & box.biggest,
      );
      return ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: ColoredBox(
          color: Colors.white,
          child: InteractiveViewer(
            key: const ValueKey('tccc-map'),
            transformationController: _transform,
            minScale: 1,
            maxScale: 5,
            boundaryMargin: const EdgeInsets.all(300),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (d) => _tap(d.localPosition),
              child: SizedBox(
                width: box.maxWidth,
                height: box.maxHeight,
                child: Stack(
                  children: [
                    Positioned.fromRect(
                      rect: _bodyRect,
                      child: Image.asset(
                        'assets/firstaid/tccc-$_side.png',
                        fit: BoxFit.fill,
                        gaplessPlayback: true,
                      ),
                    ),
                    for (final m in _record.marks.where((m) => m.side == _side))
                      Positioned(
                        left: _bodyRect.left + m.x * _bodyRect.width - 30,
                        top: _bodyRect.top + m.y * _bodyRect.height - 30,
                        child: GestureDetector(
                          onTap: () => _select(m),
                          child: Container(
                            key: ValueKey('tccc-mark-${m.id}'),
                            width: 60,
                            height: 60,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.red.withValues(alpha: .12),
                              border: Border.all(color: Colors.red.shade800),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              '×',
                              style: TextStyle(
                                color: Colors.red.shade800,
                                fontSize: 32,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
  Widget _panel(double height) {
    final mark = _selected!;
    final number = _record.marks.indexOf(mark) + 1;
    return SizedBox(
      height: height,
      child: Material(
        color: Theme.of(context).colorScheme.surface,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Mark $number',
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      final old = _record.copy();
                      setState(() {
                        _tqWarning = _record.removeTq(mark);
                        _tqConflict = null;
                        _record.marks.remove(mark);
                        _selected = null;
                      });
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: const Text('Mark removed'),
                          action: SnackBarAction(
                            label: 'Undo',
                            onPressed: () {
                              if (mounted) setState(() => _record = old);
                            },
                          ),
                        ),
                      );
                    },
                    child: const Text('Remove mark'),
                  ),
                  IconButton(
                    key: const ValueKey('tccc-close-mark'),
                    tooltip: 'Close details',
                    onPressed: () {
                      if (_pendingConflict()) return;
                      FocusManager.instance.primaryFocus?.unfocus();
                      setState(() => _selected = null);
                    },
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_tqConflict != null) ...[
                        Text(
                          _tqConflict!,
                          key: const ValueKey('tccc-tq-conflict'),
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('tccc-use-recorded-tq'),
                          onPressed: () {
                            setState(() {
                              _type.text = _record.tqType(mark);
                              _time.text = _record.tqTime(mark);
                              _tqConflict = null;
                            });
                          },
                          child: const Text('Use recorded details'),
                        ),
                      ],
                      if (_tqWarning != null) Text(_tqWarning!),
                      const Text(
                        'Mechanism of injury',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final m
                              in _allMechanisms
                                  ? tcccMechanisms
                                  : ['Blunt', 'Burn', 'GSW', 'Other'])
                            FilterChip(
                              key: ValueKey('tccc-mechanism-$m'),
                              label: Text(m),
                              selected: mark.mechanisms.contains(m),
                              onSelected: (v) {
                                setState(() {
                                  if (v) {
                                    mark.mechanisms.add(m);
                                  } else {
                                    mark.mechanisms.remove(m);
                                  }
                                });
                              },
                            ),
                          if (!_allMechanisms)
                            TextButton(
                              onPressed: () =>
                                  setState(() => _allMechanisms = true),
                              child: const Text('All mechanisms'),
                            ),
                        ],
                      ),
                      if (mark.mechanisms.contains('Other'))
                        TextField(
                          controller: _other,
                          decoration: const InputDecoration(
                            labelText: 'Other mechanism',
                          ),
                          onChanged: (v) {
                            mark.other = v;
                            _changed();
                          },
                        ),
                      if (mark.tqLimb == null)
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            key: const ValueKey('tccc-add-tq'),
                            onPressed: () {
                              setState(() {
                                mark.tqLimb = '';
                                _tqOpen = true;
                                _type.clear();
                                _time.clear();
                              });
                            },
                            icon: const Icon(Icons.add),
                            label: const Text('Add tourniquet'),
                          ),
                        ),
                      if (mark.tqLimb != null) ...[
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                'Added treatment: Tourniquet',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            IconButton(
                              tooltip: _tqOpen
                                  ? 'Collapse tourniquet'
                                  : 'Edit tourniquet',
                              onPressed: () =>
                                  setState(() => _tqOpen = !_tqOpen),
                              icon: Icon(
                                _tqOpen ? Icons.expand_less : Icons.expand_more,
                              ),
                            ),
                          ],
                        ),
                        if (_tqOpen) ...[
                          const Text('Limb (leave unselected if unknown)'),
                          Wrap(
                            spacing: 6,
                            children: [
                              for (final e in tcccLimbs.entries)
                                ChoiceChip(
                                  key: ValueKey('tccc-limb-${e.key}'),
                                  label: Text(e.value),
                                  selected: mark.tqLimb == e.key,
                                  onSelected: (v) {
                                    setState(() {
                                      final limb = v ? e.key : '';
                                      // Existing source limb data is reused, never overwritten merely by choosing its location.
                                      final existingType = _record.value(
                                        'tq_${limb}_type',
                                      );
                                      final existingTime = _record.value(
                                        'tq_${limb}_time',
                                      );
                                      if (_type.text.isEmpty &&
                                          _time.text.isEmpty &&
                                          _tqConflict == null) {
                                        _type.text = existingType;
                                        _time.text = existingTime;
                                      }
                                      _tryTq(mark, limb);
                                    });
                                  },
                                ),
                            ],
                          ),
                          TextField(
                            key: const ValueKey('tccc-tq-type'),
                            controller: _type,
                            decoration: const InputDecoration(
                              labelText: 'Type',
                            ),
                            onChanged: (_) => _updateTq(),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            key: const ValueKey('tccc-tq-time'),
                            controller: _time,
                            decoration: const InputDecoration(
                              labelText: 'Time applied (24-hour, L or Z)',
                            ),
                            onChanged: (_) => _updateTq(),
                          ),
                          TextButton(
                            onPressed: () => setState(() {
                              _tqWarning = _record.removeTq(mark);
                              _tqConflict = null;
                              _type.clear();
                              _time.clear();
                            }),
                            child: const Text('Remove tourniquet only'),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              _saveButton(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mapTools() => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Expanded(
            child: SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'front', label: Text('Front')),
                ButtonSegment(value: 'back', label: Text('Back')),
              ],
              selected: {_side},
              onSelectionChanged: (v) {
                if (_pendingConflict()) return;
                setState(() {
                  _side = v.first;
                  _selected = null;
                  _transform.value = Matrix4.identity();
                });
              },
            ),
          ),
          IconButton(
            tooltip: 'Zoom in',
            onPressed: () =>
                _transform.value = _transform.value.clone()
                  ..scaleByDouble(1.3, 1.3, 1, 1),
            icon: const Icon(Icons.zoom_in),
          ),
          IconButton(
            tooltip: 'Fit whole body',
            onPressed: () => _transform.value = Matrix4.identity(),
            icon: const Icon(Icons.fit_screen),
          ),
        ],
      ),
    );

  List<Widget> _markChips() => [
    for (final m in _record.marks)
      ActionChip(
        label: Text(
          'Mark ${_record.marks.indexOf(m) + 1}: ${[...m.mechanisms, if (m.tqLimb != null) 'Tourniquet'].join(' + ')}',
        ),
        onPressed: () {
          setState(() => _side = m.side);
          _select(m);
        },
      ),
  ];

  Widget _summary(bool split) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(child: Text(_record.title)),
              TextButton(
                onPressed: _details,
                child: const Text('More details'),
              ),
            ],
          ),
          if (_record.marks.isNotEmpty)
            if (split)
              Wrap(spacing: 8, runSpacing: 4, children: _markChips())
            else
              SizedBox(height: 54, child: ListView(scrollDirection: Axis.horizontal, children: _markChips())),
          Row(
            children: [
              Expanded(
                child: TextButton(
                  onPressed: () =>
                      _details(group: 'Observation 1'),
                  child: const Text('Add observation'),
                ),
              ),
              if (_exists)
                Expanded(
                  child: TextButton(
                    onPressed: _export,
                    child: const Text('Export PDF'),
                  ),
                ),
            ],
          ),
          if (_record.tqReviewLimbs.isNotEmpty)
            TextButton(
              key: const ValueKey('tccc-review-tq'),
              onPressed: () => _details(group: 'Tourniquets'),
              child: const Text(
                'Review retained tourniquet details',
              ),
            ),
          _saveButton(),
        ],
      ),
    );

  Widget _bodyMap({required bool split}) => Column(
    children: [
      _mapTools(),
      Padding(
        padding: const EdgeInsets.all(8),
        child: Text(split ? 'Select an injury location.' : 'Tap an injury location. Pinch to zoom.'),
      ),
      Expanded(child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: _map(),
      )),
    ],
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _exit || (!_dirty && !_busy),
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _back();
    },
    child: Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: _back),
        title: Text(_exists ? 'TCCC card' : 'New TCCC card'),
        actions: [
          PopupMenuButton<String>(
            enabled: !_busy,
            onSelected: (v) {
              if (v == 'details') {
                _details();
              } else {
                _export();
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'details',
                child: Text('Card details'),
              ),
              const PopupMenuItem(
                value: 'export',
                child: Text('Export two-sided PDF'),
              ),
            ],
          ),
        ],
      ),
      body: AbsorbPointer(
        absorbing: _busy,
        child: SafeArea(
          top: false,
          child: FirstAidFrame(builder: (context, split) => LayoutBuilder(
            builder: (context, box) {
              if (split) {
                return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Expanded(flex: 3, child: _bodyMap(split: true)),
                  const VerticalDivider(width: 24),
                  Expanded(flex: 2, child: _selected == null
                      ? SingleChildScrollView(child: _summary(true))
                      : _panel(box.maxHeight)),
                ]);
              }
              // A short landscape window or an open keyboard still needs room
              // for the body diagram, the form and the Save action.
              final height = math.max(box.maxHeight, 440.0);
              final editor = SizedBox(height: height, child: Column(children: [
                Expanded(child: _bodyMap(split: false)),
                if (_selected != null) _panel(height * .55) else _summary(false),
              ]));
              return height > box.maxHeight ? SingleChildScrollView(child: editor) : editor;
            },
          )),
        ),
      ),
    ),
  );
}
