import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';

import '../services/file_text_picker.dart';
import '../services/rss_subscription.dart';
import 'series_detail/moyi_detail_theme.dart';

/// RSS 订阅管理面板：扩展区站点列表顶部「RSS 订阅」入口打开。
/// 粘贴订阅地址添加、导入 xml/zip 文件、订阅列表刷新/删除。
Future<void> showRssManageSheet(
  BuildContext context, {
  required VoidCallback onChanged,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: moyiSheetFillNow,
    builder: (sheetContext) => _RssManageSheet(onChanged: onChanged),
  );
}

class _RssManageSheet extends StatefulWidget {
  const _RssManageSheet({required this.onChanged});

  final VoidCallback onChanged;

  @override
  State<_RssManageSheet> createState() => _RssManageSheetState();
}

class _RssManageSheetState extends State<_RssManageSheet> {
  final _urlController = TextEditingController();
  List<RssSubscription> _subs = const [];
  bool _busy = false;
  String _hint = '';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final subs = await RssSubscriptionStore.instance.list();
    if (mounted) setState(() => _subs = subs);
  }

  void _say(String text) {
    if (mounted) setState(() => _hint = text);
  }

  Future<void> _addByUrl() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) {
      _say('先粘贴 RSS 订阅地址');
      return;
    }
    setState(() => _busy = true);
    try {
      final sub = await fetchRssSubscription(url);
      await RssSubscriptionStore.instance.addUser(sub);
      _urlController.clear();
      _say('已添加「${sub.name}」${sub.items.length} 条，进扩展区站点列表');
      widget.onChanged();
      await _reload();
    } catch (error) {
      _say('添加失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importFile() async {
    setState(() => _busy = true);
    try {
      final files = await pickRawFiles(label: 'RSS 文件');
      var added = 0;
      for (final file in files) {
        final bytes = await File(file.path).readAsBytes();
        if (file.name.toLowerCase().endsWith('.zip')) {
          final archive = ZipDecoder().decodeBytes(bytes);
          for (final entry in archive.files) {
            if (!entry.isFile || !entry.name.toLowerCase().endsWith('.xml')) {
              continue;
            }
            final sub = parseRssFeed(
              utf8.decode(entry.content as List<int>, allowMalformed: true),
            );
            await RssSubscriptionStore.instance.addUser(sub);
            added++;
          }
        } else {
          final sub = parseRssFeed(utf8.decode(bytes, allowMalformed: true));
          await RssSubscriptionStore.instance.addUser(sub);
          added++;
        }
      }
      if (added > 0) {
        _say('已导入 $added 个 RSS 订阅，进扩展区站点列表');
        widget.onChanged();
        await _reload();
      }
    } catch (error) {
      _say('导入失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.of(context).viewInsets.bottom + 16,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.8,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'RSS 订阅',
                key: ValueKey('rss-manage-title'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '订阅的站点显示在扩展区站点列表，点开能播放；内置订阅开箱就有',
                style: TextStyle(fontSize: 12, color: moyiMutedOnDark),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('rss-url-input'),
                      controller: _urlController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: '粘贴 RSS 订阅地址 https://…',
                        hintStyle: TextStyle(color: moyiMutedOnDark),
                        filled: true,
                        fillColor: moyiDarkCardFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('rss-add-url'),
                    onPressed: _busy ? null : _addByUrl,
                    child: const Text('添加订阅'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('rss-import-file'),
                onPressed: _busy ? null : _importFile,
                icon: const Icon(Icons.file_upload_outlined),
                label: const Text('导入 RSS 文件（xml / zip）'),
              ),
              if (_hint.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  _hint,
                  key: const ValueKey('rss-manage-hint'),
                  style: TextStyle(fontSize: 13, color: moyiCyan),
                ),
              ],
              const SizedBox(height: 12),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _subs.length,
                  itemBuilder: (context, index) {
                    final sub = _subs[index];
                    return ListTile(
                      dense: true,
                      title: Text(
                        sub.name,
                        style: const TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        '${sub.preset ? '内置' : '自加'} · ${sub.items.length} 条',
                        style: TextStyle(color: moyiMutedOnDark, fontSize: 12),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (sub.url.isNotEmpty)
                            IconButton(
                              tooltip: '刷新订阅',
                              icon: Icon(Icons.refresh, color: moyiCyan),
                              onPressed: _busy
                                  ? null
                                  : () async {
                                      setState(() => _busy = true);
                                      try {
                                        final fresh = await RssSubscriptionStore
                                            .instance
                                            .refresh(sub);
                                        _say(
                                          '「${fresh.name}」已刷新 ${fresh.items.length} 条',
                                        );
                                        widget.onChanged();
                                        await _reload();
                                      } catch (error) {
                                        _say('刷新失败：$error');
                                      } finally {
                                        if (mounted) {
                                          setState(() => _busy = false);
                                        }
                                      }
                                    },
                            ),
                          IconButton(
                            tooltip: '删除订阅',
                            icon: Icon(
                              Icons.delete_outline,
                              color: moyiMutedOnDark,
                            ),
                            onPressed: _busy
                                ? null
                                : () async {
                                    await RssSubscriptionStore.instance.remove(
                                      sub,
                                    );
                                    _say('已删除「${sub.name}」');
                                    widget.onChanged();
                                    await _reload();
                                  },
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
