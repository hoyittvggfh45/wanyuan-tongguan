/// 自建网盘账号 sheet（DsPlayer 多媒体 UI 口径自写）：
/// 底部弹层 + 类型选择（Alist/Emby/WebDAV）+ 名称/地址/用户/
/// 密码 + 高级项（根目录/token）+ 测试连接 + 保存。用户
/// 2026-12-21 令「他的 ui 能不能添加到网盘」。
library;

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'cloud_credential_store.dart';
import 'cloud_provider_selfhosted.dart';
import 'cloud_providers.dart';

typedef SelfHostedSheetResult = ({
  String providerId,
  CloudCredentials credentials,
});

/// 弹自建网盘账号 sheet。保存成功回 (providerId, 凭证)，
/// 调用方落盘 + 刷站表；取消回 null。已有凭证按类型预填。
Future<SelfHostedSheetResult?> showSelfHostedSheet(
  BuildContext context, {
  required SelfHostedType initialType,
  required http.Client client,
  required CloudCredentialStore store,
}) {
  return showModalBottomSheet<SelfHostedSheetResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => _SelfHostedSheet(
      initialType: initialType,
      client: client,
      store: store,
    ),
  );
}

class _SelfHostedSheet extends StatefulWidget {
  const _SelfHostedSheet({
    required this.initialType,
    required this.client,
    required this.store,
  });

  final SelfHostedType initialType;
  final http.Client client;
  final CloudCredentialStore store;

  @override
  State<_SelfHostedSheet> createState() => _SelfHostedSheetState();
}

class _SelfHostedSheetState extends State<_SelfHostedSheet> {
  late SelfHostedType _type = widget.initialType;
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _root = TextEditingController();
  final _token = TextEditingController();
  bool _advanced = false;
  bool _testing = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _prefill(_type);
  }

  @override
  void dispose() {
    for (final c in [_name, _url, _user, _pass, _root, _token]) {
      c.dispose();
    }
    super.dispose();
  }

  void _prefill(SelfHostedType type) {
    final creds = widget.store.load(type.id);
    _name.text = creds?.label ?? '';
    _url.text = creds?.fields['url'] ?? '';
    _user.text = creds?.fields['user'] ?? '';
    _pass.text = creds?.fields['pass'] ?? '';
    _root.text = creds?.fields['root'] ?? '';
    _token.text = creds?.fields['token'] ?? '';
    _status = '';
  }

  CloudCredentials _credentials() {
    final old = widget.store.load(_type.id);
    return CloudCredentials(
      fields: {
        'url': _url.text.trim(),
        'user': _user.text.trim(),
        'pass': _pass.text,
        'root': _root.text.trim(),
        'token': _token.text.trim(),
        'enabled': old?.fields['enabled'] ?? '1',
      },
      savedAtMs: DateTime.now().millisecondsSinceEpoch,
      label: _name.text.trim(),
    );
  }

  String? _validate() {
    final uri = Uri.tryParse(_url.text.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return '服务器地址不正确，请填 http(s) 地址';
    }
    if (_type == SelfHostedType.emby &&
        _user.text.trim().isEmpty &&
        _token.text.trim().isEmpty) {
      return 'Emby 要填用户名密码，或在高级项填 API 密钥';
    }
    return null;
  }

  Future<void> _test() async {
    final error = _validate();
    if (error != null) {
      setState(() => _status = error);
      return;
    }
    setState(() {
      _testing = true;
      _status = '正在测试连接…';
    });
    try {
      final count = await selfHostedProviderOf(
        _type,
      ).testConnection(widget.client, _credentials());
      if (mounted) {
        setState(() => _status = '连接成功，根目录 $count 个条目');
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _status = e is CloudDriveException ? e.message : '连接失败：$e',
        );
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _save() {
    final error = _validate();
    if (error != null) {
      setState(() => _status = error);
      return;
    }
    Navigator.of(
      context,
    ).pop((providerId: _type.id, credentials: _credentials()));
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    bool obscure = false,
    TextInputType? keyboard,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        obscureText: obscure,
        keyboardType: keyboard,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.store.load(_type.id) != null;
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              editing ? '编辑自建网盘' : '添加自建网盘',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                for (final type in SelfHostedType.values)
                  ChoiceChip(
                    key: ValueKey('selfhosted_type_${type.id}'),
                    label: Text(type.label),
                    selected: _type == type,
                    onSelected: (_) => setState(() {
                      _type = type;
                      _prefill(type);
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            _field(_name, '名称', hint: '如 家里 Emby（可空）'),
            _field(
              _url,
              '服务器地址',
              hint: _type.urlHint,
              keyboard: TextInputType.url,
            ),
            _field(_user, '用户名', hint: '没有账号可空'),
            _field(_pass, '密码', obscure: true),
            ExpansionTile(
              title: const Text('高级项'),
              tilePadding: EdgeInsets.zero,
              initiallyExpanded: _advanced,
              onExpansionChanged: (v) => _advanced = v,
              children: [
                if (_type != SelfHostedType.emby)
                  _field(_root, '根目录', hint: '默认 /，如 /影视'),
                _field(
                  _token,
                  _type == SelfHostedType.emby ? 'API 密钥' : '令牌',
                  hint: '可空，填了优先用令牌',
                  obscure: true,
                ),
              ],
            ),
            if (_status.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                _status,
                key: const ValueKey('selfhosted_status'),
                style: TextStyle(
                  color: _status.startsWith('连接成功')
                      ? Colors.green
                      : Theme.of(context).colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              children: [
                OutlinedButton(
                  key: const ValueKey('selfhosted_test'),
                  onPressed: _testing ? null : _test,
                  child: const Text('测试连接'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  key: const ValueKey('selfhosted_save'),
                  onPressed: _save,
                  child: const Text('保存'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
