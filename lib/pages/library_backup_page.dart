import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:share_plus/share_plus.dart' as share_plus;

import '../models/library_backup.dart';
import '../services/app_backup_service.dart';
import '../services/app_log.dart';
import '../services/file_text_picker.dart';
import '../services/library_backup_service.dart';
import '../widgets/series_detail/moyi_detail_theme.dart';
import '../widgets/data_transfer_widgets.dart';
import '../widgets/settings/settings_widgets.dart';
import 'fanqie_history_import_page.dart';

class LibraryBackupPage extends StatefulWidget {
  const LibraryBackupPage({super.key});

  @override
  State<LibraryBackupPage> createState() => _LibraryBackupPageState();
}

class _LibraryBackupPageState extends State<LibraryBackupPage> {
  final _service = LibraryBackupService();
  final _appBackup = AppBackupService();
  File? _lastFullBackup;
  File? _restoreFile;
  AppBackupManifest? _restoreManifest;
  LibraryBackup? _preview;
  String? _busy;
  String? _message;
  bool _error = false;
  final _previewKey = GlobalKey();
  final _messageKey = GlobalKey();

  Future<void> _run(
    String label,
    Future<void> Function() action, {
    bool restoring = false,
  }) async {
    if (_busy != null) return;
    setState(() {
      _busy = label;
      _message = null;
      _error = false;
    });
    try {
      await action();
    } catch (error, stack) {
      AppLog.e('backup', '$label 失败: $error', stack: stack);
      if (!mounted) return;
      setState(() {
        _error = true;
        _message = restoring && error is! FormatException
            ? '恢复未完成，部分记录可能已写入。可重试同一文件，已存在的数据会保留。失败已写入日志。'
            : switch (error) {
                FormatException() => error.message,
                PlatformException() => error.message ?? '文件操作失败，请重试',
                MissingPluginException() => '当前运行环境不支持系统文件选择器',
                _ => '无法完成操作，请确认本机数据已加载、存储空间充足后重试',
              };
      });
    } finally {
      if (mounted) {
        setState(() => _busy = null);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final target =
              (_message != null ? _messageKey : _previewKey).currentContext;
          if (target != null) {
            unawaited(
              Scrollable.ensureVisible(
                target,
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 220),
                alignment: .1,
              ),
            );
          }
        });
      }
    }
  }

  Future<void> _export() => _run('正在导出，请在系统窗口选择保存位置…', () async {
    final backup = await _service.capture();
    if (!mounted) return;
    final saved = await _service.export(backup);
    if (!mounted) return;
    setState(() {
      _message = saved
          ? '备份文件已保存：${_counts(backup)}。\n'
                '将这个文件传到新手机，在本页选择导入即可。'
                '${backup.excludedLocalRecords > 0 ? '\n已排除 ${backup.excludedLocalRecords} 条本地书籍相关记录。' : ''}'
          : '已取消导出';
    });
  });

  Future<void> _pick() => _run('请选择备份文件，读取后会显示预览…', () async {
    setState(() => _preview = null);
    final backup = await _service.pick();
    if (!mounted) return;
    setState(() {
      _preview = backup;
      if (backup == null) _message = '已取消选择';
    });
  });

  Future<void> _restore() async {
    final backup = _preview;
    if (backup == null) return;
    await _run('正在恢复，请稍候…', () async {
      final result = await _service.restore(backup);
      if (!mounted) return;
      setState(() {
        _preview = null;
        _message =
            '恢复完成：新增 ${result.shelf} 条收藏、${result.history} 条进度、'
            '${result.episodes} 集已看标记。\n'
            '保留本机已有收藏/进度 '
            '${backup.shelf.length + backup.history.length - result.shelf - result.history} 条。';
      });
    }, restoring: true);
  }

  static String _counts(LibraryBackup backup) =>
      '${backup.shelf.length} 条收藏、${backup.history.length} 条进度、'
      '${backup.episodeCount} 集已看标记';

  // 一键全量备份：插件/站点/历史/收藏/设置/已装清单一个文件。
  Future<void> _fullBackup() => _run('正在打包备份，插件多时请稍候…', () async {
    final result = await _appBackup.createBackup();
    if (!mounted) return;
    setState(() {
      _lastFullBackup = result.file;
      _message =
          '全量备份已保存（${result.sizeLabel}）：${result.file.path}\n'
          '含 ${result.files} 个插件/站点文件、${result.hiveRecords} 条历史收藏、'
          '${result.prefsKeys} 项设置与已装清单。\n'
          '重装后在本页选这个文件一键恢复，不用重装插件。'
          '鉴权绑定不在备份里，恢复也不会动本机鉴权。';
    });
  });

  Future<void> _shareFullBackup() async {
    final file = _lastFullBackup;
    if (file == null) return;
    await _run('正在打开系统分享…', () async {
      final result = await share_plus.Share.shareXFiles(
        [share_plus.XFile(file.path)],
        subject: '鸿蒙视界全量备份',
        text: '',
      );
      if (!mounted) return;
      if (result.status == share_plus.ShareResultStatus.unavailable) {
        setState(() {
          _error = true;
          _message = '系统分享调不起来，备份文件在：${file.path}，可用文件管理器发送。';
        });
      }
    });
  }

  Future<void> _pickFullRestore() => _run('请选择全量备份文件，读取后会显示预览…', () async {
    setState(() {
      _restoreFile = null;
      _restoreManifest = null;
    });
    final picked = await pickRawFiles(label: '全量备份文件');
    if (!mounted) return;
    if (picked.isEmpty) {
      setState(() => _message = '已取消选择');
      return;
    }
    final file = File(picked.first.path);
    final manifest = await _appBackup.readManifest(file);
    if (!mounted) return;
    setState(() {
      _restoreFile = file;
      _restoreManifest = manifest;
    });
  });

  Future<void> _fullRestore() async {
    final file = _restoreFile;
    if (file == null) return;
    await _run('正在恢复插件、站点与数据，请稍候…', () async {
      final result = await _appBackup.restoreBackup(file);
      if (!mounted) return;
      setState(() {
        _restoreFile = null;
        _restoreManifest = null;
        _message =
            '恢复完成：${result.files} 个插件/站点文件、'
            '${result.hiveRecords} 条历史收藏、${result.prefsKeys} 项设置与已装清单已生效，'
            '不用重装插件。\n本机鉴权绑定未被覆盖。';
      });
    }, restoring: true);
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final enabled = _busy == null;
    final exportedAt = preview?.createdAt.toLocal().toString().split('.').first;
    return PopScope(
      canPop: enabled,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: settingsAppBar(context, title: '备份与导入'),
        body: MoyiPageBackground(
          child: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  children: [
                    const DataTransferHeader(
                      icon: LucideIcons.database,
                      title: '重装不用重装插件',
                      subtitle: '一键备份插件、站点、历史、收藏与设置，恢复直接生效。',
                    ),
                    const SettingsSectionHeader(title: '一键全量备份'),
                    SettingsGroupCard(
                      children: [
                        SettingsRow(
                          icon: LucideIcons.package,
                          iconTile: true,
                          title: '一键备份全部',
                          subtitle: '插件/站点/历史/收藏/设置/已装清单打包成一个文件，存到下载目录',
                          enabled: enabled,
                          onTap: enabled ? _fullBackup : null,
                        ),
                        if (_lastFullBackup != null)
                          SettingsRow(
                            icon: LucideIcons.share_2,
                            iconTile: true,
                            title: '分享备份文件',
                            subtitle: _lastFullBackup!.path,
                            enabled: enabled,
                            onTap: enabled ? _shareFullBackup : null,
                          ),
                        SettingsRow(
                          icon: LucideIcons.rotate_ccw,
                          iconTile: true,
                          title: '一键恢复全部',
                          subtitle: _restoreManifest == null
                              ? '选备份文件恢复，不用重装插件；不覆盖本机鉴权'
                              : '重新选择其他备份文件',
                          enabled: enabled,
                          onTap: enabled ? _pickFullRestore : null,
                        ),
                      ],
                    ),
                    if (_restoreManifest case final manifest?) ...[
                      const SettingsSectionHeader(title: '全量恢复预览'),
                      SettingsGroupCard(
                        showDividers: false,
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '备份于 ${manifest.createdAt.toLocal().toString().split('.').first}：'
                                  '${manifest.files} 个插件/站点文件、'
                                  '${manifest.hiveRecords} 条历史收藏、'
                                  '${manifest.prefsKeys} 项设置与已装清单。\n'
                                  '恢复会覆盖同名插件、站点与设置；本机鉴权绑定不被覆盖。',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    height: 1.6,
                                  ),
                                ),
                                const SizedBox(height: 14),
                                DataTransferAction(
                                  label: '确认恢复全部',
                                  onPressed: enabled ? _fullRestore : null,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SettingsSectionHeader(title: '书架备份'),
                    SettingsGroupCard(
                      children: [
                        SettingsRow(
                          icon: LucideIcons.download,
                          iconTile: true,
                          title: '导出备份',
                          subtitle: '保存收藏、阅读进度与已看剧集',
                          enabled: enabled,
                          onTap: enabled ? _export : null,
                        ),
                        SettingsRow(
                          icon: LucideIcons.file_input,
                          iconTile: true,
                          title: '从备份文件恢复',
                          subtitle: preview == null
                              ? '选择 FQApp 备份文件，预览后再合并'
                              : '重新选择其他 FQApp 备份',
                          enabled: enabled,
                          onTap: enabled ? _pick : null,
                        ),
                      ],
                    ),
                    const SettingsSectionHeader(title: '其他来源'),
                    SettingsGroupCard(
                      children: [
                        SettingsRow(
                          icon: LucideIcons.book_open,
                          iconTile: true,
                          title: '导入番茄书架',
                          subtitle: '网页登录、最近采集和旧版历史文件',
                          enabled: enabled,
                          onTap: enabled
                              ? () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                    builder: (_) =>
                                        const FanqieHistoryImportPage(),
                                  ),
                                )
                              : null,
                        ),
                      ],
                    ),
                    if (preview != null) ...[
                      SettingsSectionHeader(title: '恢复预览', key: _previewKey),
                      SettingsGroupCard(
                        showDividers: false,
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '备份于 $exportedAt',
                                  style: TextStyle(
                                    color: moyiMutedOnDark,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 14),
                                DataTransferStats(
                                  values: {
                                    '收藏': preview.shelf.length,
                                    '进度': preview.history.length,
                                    '已看剧集': preview.episodeCount,
                                  },
                                ),
                                const SizedBox(height: 14),
                                Text(
                                  '只补充缺失的收藏与进度，保留本机已有记录。已看剧集会合并，可重复导入。',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    height: 1.6,
                                  ),
                                ),
                                if (preview.excludedLocalRecords > 0) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    '此备份不含 ${preview.excludedLocalRecords} 条本地书籍记录。',
                                    style: TextStyle(
                                      color: moyiMutedOnDark,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (_message case final message?) ...[
                      const SizedBox(height: 16),
                      DataTransferNotice(
                        key: _messageKey,
                        message: message,
                        error: _error,
                      ),
                    ],
                    const SizedBox(height: 24),
                    SettingsGroupCard(
                      showDividers: false,
                      children: [
                        ExpansionTile(
                          title: Text(
                            '备份包含哪些内容？',
                            style: TextStyle(color: Colors.white, fontSize: 14),
                          ),
                          tilePadding: const EdgeInsets.symmetric(
                            horizontal: 16,
                          ),
                          childrenPadding: const EdgeInsets.fromLTRB(
                            16,
                            0,
                            16,
                            16,
                          ),
                          children: [
                            Text(
                              '包含在线小说、听书、漫画、短剧和漫剧的收藏、已保存进度，以及已看剧集。\n\n'
                              '本地 TXT / EPUB 原文件、下载缓存、阅读时长、划线和应用设置需另行保留。\n\n'
                              '导出前请退出阅读或暂停播放，让当前进度保存；换手机时传输备份文件，再在这里恢复。',
                              style: TextStyle(
                                color: moyiMutedOnDark,
                                fontSize: 13,
                                height: 1.7,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        bottomNavigationBar: _busy != null || preview != null
            ? SafeArea(
                top: false,
                child: Container(
                  color: moyiSheetFillNow,
                  padding: const EdgeInsets.all(16),
                  child: _busy != null
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const LinearProgressIndicator(),
                            const SizedBox(height: 10),
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                _busy!,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        )
                      : DataTransferAction(
                          label: '确认恢复到本机',
                          onPressed: _restore,
                        ),
                ),
              )
            : null,
      ),
    );
  }
}
