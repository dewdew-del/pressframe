import 'dart:io';

import 'package:flutter/foundation.dart';

import 'engine/decode.dart';
import 'engine/geometry.dart';
import 'export/exporter.dart';
import 'models/batch_item.dart';
import 'models/edit_params.dart';
import 'models/template.dart';

enum FlagFilter { all, picks, hideRejects }

bool isSupportedPath(String path) =>
    RegExp(r'\.(jpe?g|png|cr3|cr2|arw)$', caseSensitive: false).hasMatch(path);

/// Turns picked or dropped paths into batch items. Folders are opened one level deep,
/// unsupported files are ignored, paths in [existing] or listed twice are dropped, and
/// files that cannot be read end up in `skipped`.
Future<({List<BatchItem> items, List<String> skipped})> importPaths(
  List<String> paths, {
  Set<String> existing = const {},
}) async {
  final files = <String>[];
  for (final path in paths) {
    if (FileSystemEntity.isDirectorySync(path)) {
      try {
        files.addAll(
          Directory(path).listSync().whereType<File>().map((f) => f.path).toList()..sort(),
        );
      } on FileSystemException {
        // a folder we may not open simply adds nothing
      }
    } else {
      files.add(path);
    }
  }
  final seen = {...existing};
  final items = <BatchItem>[], skipped = <String>[];
  for (final path in files) {
    if (!isSupportedPath(path) || !seen.add(path)) continue;
    try {
      final p = await probe(path);
      items.add(BatchItem(path: path, isRaw: p.isRaw, width: p.width, height: p.height));
    } on DecodeFailure {
      skipped.add(path);
    }
  }
  return (items: items, skipped: skipped);
}

/// All app state for the current batch of photos.
///
/// Two kinds of listeners: [addListener] hears every committed change; [liveEdit] hears
/// slider movement while dragging, so only the preview repaints during a drag.
class Session extends ChangeNotifier {
  final List<BatchItem> _items = [];
  int _selected = 0;
  // Undo history per photo, keyed by path. Each entry is the photo before a change.
  final Map<String, List<BatchItem>> _undo = {}, _redo = {};
  BatchItem? _dragStart; // the photo as it was before the current slider drag
  EditParams? _clipboard;

  final ValueNotifier<int> _live = ValueNotifier(0);
  Listenable get liveEdit => _live;

  /// True while the user holds the "before" key or presses the photo.
  final ValueNotifier<bool> showBefore = ValueNotifier(false);

  /// Thirds grid drawn over the photo (laptop tool).
  final ValueNotifier<bool> showGrid = ValueNotifier(false);

  List<BatchItem> get items => List.unmodifiable(_items);
  int get selectedIndex => _selected;
  BatchItem? get selected => _items.isEmpty ? null : _items[_selected];

  FlagFilter _filter = FlagFilter.hideRejects;
  FlagFilter get filter => _filter;
  set filter(FlagFilter f) => _set(() => _filter = f);

  String? _landscapeTemplate, _portraitTemplate; // Template.name
  String? get landscapeTemplate => _landscapeTemplate;
  set landscapeTemplate(String? v) => _set(() => _landscapeTemplate = v);
  String? get portraitTemplate => _portraitTemplate;
  set portraitTemplate(String? v) => _set(() => _portraitTemplate = v);

  OutputShape _landscapeShape = OutputShape.original, _portraitShape = OutputShape.original;
  OutputShape get landscapeShape => _landscapeShape;
  set landscapeShape(OutputShape v) => _set(() => _landscapeShape = v);
  OutputShape get portraitShape => _portraitShape;
  set portraitShape(OutputShape v) => _set(() => _portraitShape = v);

  String _creditText = '';
  String get creditText => _creditText;
  set creditText(String v) => _set(() => _creditText = v);
  CreditStyle _credit = const CreditStyle();
  CreditStyle get credit => _credit;
  set credit(CreditStyle v) => _set(() => _credit = v);

  /// Names offered in the credit dropdowns. They outlive the session; main.dart saves them.
  List<String> _creditNames = [];
  List<String> get creditNames => List.unmodifiable(_creditNames);
  void setCreditNames(List<String> names) => _set(() => _creditNames = [...names]);
  void addCreditName(String name) {
    if (!_creditNames.contains(name)) setCreditNames([..._creditNames, name]);
  }

  bool _portrait(BatchItem i) {
    final size = orientedSize(i.width, i.height, i.quarterTurns);
    return size.height > size.width; // square counts as landscape
  }

  /// The output shape for this photo: its own override, else the batch shape for its
  /// orientation after rotation.
  OutputShape shapeFor(BatchItem item) =>
      item.shapeOverride ?? (_portrait(item) ? _portraitShape : _landscapeShape);

  /// The template name for this photo. An override of '' means "no template".
  String? templateFor(BatchItem item) =>
      item.templateOverride ?? (_portrait(item) ? _portraitTemplate : _landscapeTemplate);

  /// Everything needed to render [item]. The template is null when none is chosen, when it
  /// was deleted, or when it is a frame that does not fit the photo's output shape.
  RenderSpec specFor(BatchItem item, List<Template> templates) {
    final shape = shapeFor(item);
    final name = templateFor(item);
    Template? template;
    for (final t in templates) {
      if (t.name == name) template = t;
    }
    if (template is FrameTemplate && !frameFits(template, shape)) template = null;
    return (
      item: item,
      shape: shape,
      template: template,
      creditText: item.creditOverride ?? _creditText,
      credit: _credit,
    );
  }

  void _set(void Function() change) {
    change();
    notifyListeners();
  }

  bool _visible(BatchItem i) => switch (_filter) {
    FlagFilter.all => true,
    FlagFilter.picks => i.flag == Flag.pick,
    FlagFilter.hideRejects => i.flag != Flag.reject,
  };

  List<int> get visibleIndexes => [
    for (var i = 0; i < _items.length; i++)
      if (_visible(_items[i])) i,
  ];

  /// Photos that will be exported: everything not rejected, whatever the filter shows.
  List<BatchItem> get exportable => [
    for (final i in _items)
      if (i.flag != Flag.reject) i,
  ];

  void addItems(List<BatchItem> items) {
    if (items.isEmpty) return;
    _items.addAll(items);
    notifyListeners();
  }

  /// Drops every photo and its edit history; batch choices (templates, shapes, credit) stay.
  void clear() {
    _items.clear();
    _undo.clear();
    _redo.clear();
    _selected = 0;
    _dragStart = null;
    notifyListeners();
  }

  /// Takes one photo out of the batch. The file on disk is not touched.
  void remove(int index) {
    if (index < 0 || index >= _items.length) return;
    _endDrag();
    final path = _items.removeAt(index).path;
    _undo.remove(path);
    _redo.remove(path);
    if (_selected > index || _selected >= _items.length) _selected = _selected > 0 ? _selected - 1 : 0;
    notifyListeners();
  }

  /// Adds the photos behind [paths] and returns the files that could not be read.
  Future<List<String>> import(List<String> paths) async {
    final result = await importPaths(paths, existing: {for (final i in _items) i.path});
    addItems(result.items);
    return result.skipped;
  }

  /// What "Continue where you stopped?" brings back. Undo history is not kept.
  Map<String, dynamic> toJson() => {
    'items': [for (final i in _items) i.toJson()],
    'selected': _selected,
    'filter': _filter.name,
    'landscapeTemplate': _landscapeTemplate,
    'portraitTemplate': _portraitTemplate,
    'landscapeShape': _landscapeShape.name,
    'portraitShape': _portraitShape.name,
    'creditText': _creditText,
    'credit': _credit.toJson(),
  };

  /// Loads a saved session, dropping photos whose file is gone. Returns how many came back.
  int restore(Map<String, dynamic> j) {
    _items.clear();
    _undo.clear();
    _redo.clear();
    for (final e in j['items'] as List? ?? const []) {
      try {
        final item = BatchItem.fromJson(e as Map<String, dynamic>);
        if (File(item.path).existsSync()) _items.add(item);
      } on Object {
        // one bad entry does not lose the others
      }
    }
    _selected = ((j['selected'] as int?) ?? 0).clamp(0, _items.isEmpty ? 0 : _items.length - 1);
    _filter = enumByName(FlagFilter.values, j['filter'], FlagFilter.hideRejects);
    _landscapeTemplate = j['landscapeTemplate'] as String?;
    _portraitTemplate = j['portraitTemplate'] as String?;
    _landscapeShape = enumByName(OutputShape.values, j['landscapeShape'], OutputShape.original);
    _portraitShape = enumByName(OutputShape.values, j['portraitShape'], OutputShape.original);
    _creditText = j['creditText'] as String? ?? '';
    _credit = CreditStyle.fromJson(j['credit'] as Map<String, dynamic>? ?? const {});
    notifyListeners();
    return _items.length;
  }

  void select(int index) {
    if (index < 0 || index >= _items.length || index == _selected) return;
    _endDrag();
    _selected = index;
    notifyListeners();
  }

  /// Moves to the next (+1) or previous (-1) visible photo.
  void selectNext(int direction) {
    final visible = visibleIndexes;
    if (visible.isEmpty) return;
    final candidates = direction > 0
        ? visible.where((i) => i > _selected)
        : visible.reversed.where((i) => i < _selected);
    if (candidates.isNotEmpty) select(candidates.first);
  }

  void _push(BatchItem before) {
    (_undo[before.path] ??= []).add(before);
    _redo.remove(before.path);
  }

  // A drag that never got its final "commit" still becomes one undo step.
  void _endDrag() {
    final start = _dragStart;
    if (start == null) return;
    _dragStart = null;
    if (!identical(start, _items[_selected])) _push(start);
  }

  /// commit=false while a slider is being dragged, true when it is released.
  void setEdit(EditParams e, {required bool commit}) =>
      updateLive((i) => i.copyWith(edit: e), commit: commit);

  /// A change that arrives many times during one drag (slider, crop handle). The whole
  /// drag becomes a single undo step when it ends with commit=true.
  void updateLive(BatchItem Function(BatchItem) change, {required bool commit}) {
    final current = selected;
    if (current == null) return;
    _dragStart ??= current;
    _items[_selected] = change(current);
    if (commit) {
      _endDrag();
      notifyListeners();
    } else {
      _live.value++;
    }
  }

  /// Any other change to the selected photo (crop, rotate, overrides): one undo step.
  void updateSelected(BatchItem Function(BatchItem) change) {
    final current = selected;
    if (current == null) return;
    _endDrag();
    _push(current);
    _items[_selected] = change(current);
    notifyListeners();
  }

  bool get canUndo => selected != null && (_undo[selected!.path]?.isNotEmpty ?? false);
  bool get canRedo => selected != null && (_redo[selected!.path]?.isNotEmpty ?? false);

  void undo() => _step(_undo, _redo);
  void redo() => _step(_redo, _undo);

  void _step(Map<String, List<BatchItem>> from, Map<String, List<BatchItem>> to) {
    final current = selected;
    if (current == null) return;
    _endDrag();
    final stack = from[current.path];
    if (stack == null || stack.isEmpty) return;
    (to[current.path] ??= []).add(current);
    // Flags are not part of undo: undoing a slider must not un-reject a photo.
    _items[_selected] = stack.removeLast().copyWith(flag: current.flag);
    notifyListeners();
  }

  void resetEdit() => updateSelected((i) => i.copyWith(edit: EditParams.neutral));

  void setFlag(Flag f) {
    final current = selected;
    if (current == null) return;
    _endDrag();
    _items[_selected] = current.copyWith(flag: f);
    if (!_visible(_items[_selected])) {
      // The photo just left the filmstrip: move to the next visible one, else the previous.
      final visible = visibleIndexes;
      if (visible.isNotEmpty) {
        _selected = visible.firstWhere((i) => i > _selected, orElse: () => visible.last);
      }
    }
    notifyListeners();
  }

  void copyEdit() => _clipboard = selected?.edit;

  void pasteEdit() {
    final clip = _clipboard;
    if (clip == null || selected == null) return;
    updateSelected((i) => i.copyWith(edit: clip));
  }

  /// Copies the selected photo's sliders (not its crop) to every non-rejected photo.
  void applyEditToAll() {
    final current = selected;
    if (current == null) return;
    _endDrag();
    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      if (i == _selected || item.flag == Flag.reject || item.edit == current.edit) continue;
      _push(item);
      _items[i] = item.copyWith(edit: current.edit);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _live.dispose();
    showBefore.dispose();
    showGrid.dispose();
    super.dispose();
  }
}
