part of 'library_page.dart';

/// 书架整理：排序 / 筛选 / 分组 / 置顶 / 清空确认。
/// 上游对应 _openViewSheet/_openFilterSheet/_openCategorySheet、
/// ShelfGroupStore、shelf-pin-action 与经典版清空确认；本地按
/// 同一行为自研，状态存 ShelfOrganizeStore，不动书架记录本身。
mixin _LibraryShelfOrganize on _LibraryPageActions {
  /// 整理态变更统一入口：失效可见缓存、翻页回第一页、落盘偏好。
  void _organizeChanged({bool resetWindow = true}) {
    setState(() {
      _dataGeneration++;
      _invalidateVisibleEntries();
      if (resetWindow) _pager.reset();
      _entered.clear();
    });
    unawaited(ShelfOrganizeStore.save(_organize));
  }

  @override
  bool _matchesOrganize(_ShelfEntry entry) {
    final organize = _organize;
    if (organize.group.isNotEmpty) {
      final assigned = organize.groupOf[entry.selectionKey];
      if (organize.group == shelfUnfiledGroup) {
        if (assigned != null) return false;
      } else if (assigned != organize.group) {
        return false;
      }
    }
    switch (organize.reading) {
      case ShelfReadingFilter.all:
        break;
      case ShelfReadingFilter.unread:
        if (entry.readTime != null) return false;
      case ShelfReadingFilter.reading:
        if (entry.readTime == null || entry._finished) return false;
      case ShelfReadingFilter.finished:
        if (!entry._finished) return false;
    }
    switch (organize.source) {
      case ShelfSourceFilter.all:
        break;
      case ShelfSourceFilter.local:
        if (!ImportedBookStore.isLocalBookId(entry.item.id)) return false;
      case ShelfSourceFilter.online:
        if (ImportedBookStore.isLocalBookId(entry.item.id)) return false;
    }
    return true;
  }

  int get _tabEntryCount => switch (_tab) {
    1 => _comics.length,
    2 => _audios.length,
    3 => _dramas.length,
    4 => _films.length,
    _ => _novels.length,
  };

  @override
  Future<void> _openSortSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('排序方式')),
            for (final mode in ShelfSortMode.values)
              ListTile(
                key: Key('shelf-sort-${mode.name}'),
                title: Text(mode.label),
                trailing: _organize.sort == mode
                    ? const Icon(LucideIcons.check)
                    : null,
                onTap: () {
                  Navigator.pop(sheetContext);
                  if (_organize.sort == mode) return;
                  _organize.sort = mode;
                  _organizeChanged();
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Future<void> _openFilterSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ListTile(title: Text('筛选')),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text('阅读状态'),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final filter in ShelfReadingFilter.values)
                      ChoiceChip(
                        key: Key('shelf-filter-reading-${filter.name}'),
                        label: Text(filter.label),
                        selected: _organize.reading == filter,
                        onSelected: (_) {
                          Navigator.pop(sheetContext);
                          _organize.reading = filter;
                          _organizeChanged();
                        },
                      ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('来源'),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final filter in ShelfSourceFilter.values)
                      ChoiceChip(
                        key: Key('shelf-filter-source-${filter.name}'),
                        label: Text(filter.label),
                        selected: _organize.source == filter,
                        onSelected: (_) {
                          Navigator.pop(sheetContext);
                          _organize.source = filter;
                          _organizeChanged();
                        },
                      ),
                  ],
                ),
              ),
              if (_organize.hasActiveFilter)
                ListTile(
                  key: const Key('shelf-clear-filters'),
                  leading: const Icon(LucideIcons.x),
                  title: const Text('清除全部筛选'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _organize.clearFilters();
                    _organizeChanged();
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Future<void> _openGroupSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(title: Text('分组')),
              _groupTile(sheetContext, '', '全部'),
              _groupTile(sheetContext, shelfUnfiledGroup, '未分组'),
              for (final group in _organize.groups)
                ListTile(
                  key: Key('shelf-group-$group'),
                  title: Text(group),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_organize.group == group)
                        const Icon(LucideIcons.check),
                      IconButton(
                        key: Key('shelf-group-delete-$group'),
                        tooltip: '删除分组',
                        icon: const Icon(LucideIcons.trash, size: 18),
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          _deleteGroup(group);
                        },
                      ),
                    ],
                  ),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _organize.group = group;
                    _organizeChanged();
                  },
                ),
              ListTile(
                key: const Key('shelf-group-create'),
                leading: const Icon(LucideIcons.plus),
                title: const Text('新建分组'),
                onTap: () async {
                  Navigator.pop(sheetContext);
                  final name = await _promptGroupName();
                  if (name == null || !mounted) return;
                  _organize.groups = [..._organize.groups, name];
                  _organize.group = name;
                  _organizeChanged();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _groupTile(BuildContext sheetContext, String value, String label) {
    return ListTile(
      key: Key('shelf-group-${value.isEmpty ? 'all' : value}'),
      title: Text(label),
      trailing: _organize.group == value ? const Icon(LucideIcons.check) : null,
      onTap: () {
        Navigator.pop(sheetContext);
        _organize.group = value;
        _organizeChanged();
      },
    );
  }

  void _deleteGroup(String group) {
    _organize.groups = [
      for (final name in _organize.groups)
        if (name != group) name,
    ];
    _organize.groupOf.removeWhere((_, assigned) => assigned == group);
    if (_organize.group == group) _organize.group = '';
    _organizeChanged();
  }

  Future<String?> _promptGroupName() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('新建分组'),
        content: TextField(
          key: const Key('shelf-group-name-input'),
          controller: controller,
          autofocus: true,
          maxLength: 20,
          decoration: const InputDecoration(hintText: '分组名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('shelf-group-name-confirm'),
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    controller.dispose();
    final trimmed = name?.trim() ?? '';
    if (!isShelfGroupNameValid(trimmed, _organize.groups)) {
      if (trimmed.isNotEmpty && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('分组名称无效或已存在')));
      }
      return null;
    }
    return trimmed;
  }

  /// 编辑态：把选中条目移动至分组（或移出分组）。
  Future<void> _moveSelectedToGroup() async {
    if (_selected.isEmpty) return;
    final selected = Set<String>.of(_selected);
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text('移动 ${selected.length} 本至分组')),
              ListTile(
                key: const Key('shelf-move-group-unfiled'),
                title: const Text('未分组'),
                onTap: () {
                  Navigator.pop(sheetContext);
                  for (final key in selected) {
                    _organize.groupOf.remove(key);
                  }
                  _organizeChanged(resetWindow: false);
                },
              ),
              for (final group in _organize.groups)
                ListTile(
                  key: Key('shelf-move-group-$group'),
                  title: Text(group),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    for (final key in selected) {
                      _organize.groupOf[key] = group;
                    }
                    _organizeChanged(resetWindow: false);
                  },
                ),
              ListTile(
                key: const Key('shelf-move-group-create'),
                leading: const Icon(LucideIcons.plus),
                title: const Text('新建分组并移动'),
                onTap: () async {
                  Navigator.pop(sheetContext);
                  final name = await _promptGroupName();
                  if (name == null || !mounted) return;
                  _organize.groups = [..._organize.groups, name];
                  for (final key in selected) {
                    _organize.groupOf[key] = name;
                  }
                  _organizeChanged(resetWindow: false);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  bool get _allSelectedPinned =>
      _selected.isNotEmpty &&
      _selected.every((key) => _organize.pinned.contains(key));

  /// 编辑态置顶/取消置顶：置顶条目在任何排序下都排最前。
  void _togglePinSelected() {
    if (_selected.isEmpty) return;
    if (_allSelectedPinned) {
      _organize.pinned.removeAll(_selected);
    } else {
      _organize.pinned.addAll(_selected);
    }
    _organizeChanged(resetWindow: false);
  }

  /// 清空当前列表：先确认并明示本数，误删不可撤销（移出单本
  /// 有撤销条，整批清空没有）。
  @override
  Future<void> _confirmClearSection() async {
    final entries = _visibleEntries;
    if (entries.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清空本分区'),
        content: Text('将移出当前列表的 ${entries.length} 本，阅读记录会保留。此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('shelf-clear-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ShelfStore.instance.removeKeys([
      for (final entry in entries) ShelfStore.keyOf(entry.item),
    ]);
    // 本地导入书清空时连同文件一起删，与编辑态移出口径一致。
    for (final entry in entries) {
      if (ImportedBookStore.isLocalBookId(entry.item.id)) {
        try {
          await ImportedBookStore.instance.deleteBook(entry.item.id);
        } catch (_) {}
      }
    }
    if (mounted) _load();
  }
}
