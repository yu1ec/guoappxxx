import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core_bridge.dart';
import 'local_store.dart';
import 'resource_settings.dart';
import 'sources_screen.dart';
import 'widgets.dart';

class ProxySettingsScreen extends StatefulWidget {
  const ProxySettingsScreen({
    super.key,
    required this.repository,
    required this.store,
  });
  final AppRepository repository;
  final LocalStore store;

  @override
  State<ProxySettingsScreen> createState() => _ProxySettingsScreenState();
}

class _ProxySettingsScreenState extends State<ProxySettingsScreen> {
  final _proxy = TextEditingController();
  late final int _epoch = widget.store.profileEpoch;
  ResourceSettings? _settings;
  String _mode = 'auto';
  bool _busy = false, _testing = false, _showProxy = false, _vpn = false;
  String? _error, _testMessage;

  bool get _allowed =>
      widget.store.profileEpoch == _epoch &&
      !widget.store.locked &&
      widget.store.profile.admin;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _proxy.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final settings = await widget.repository.resourceSettings();
      final vpn = await _vpnActive();
      if (!mounted || !_allowed) return;
      setState(() {
        _settings = settings;
        _mode = settings.proxyMode;
        _proxy.text = settings.proxyUrl;
        _vpn = vpn;
        _error = null;
      });
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<bool> _vpnActive() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await const MethodChannel(
            'duanju/device',
          ).invokeMethod<bool>('vpnActive') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _save() async {
    final current = _settings;
    if (_busy || !_allowed || current == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final settings = await widget.repository.saveResourceSettings(
        current.copyWith(proxyMode: _mode, proxyUrl: _proxy.text.trim()),
      );
      if (!mounted || !_allowed) return;
      setState(() => _settings = settings);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('代理设置已保存，将用于后续请求')));
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test() async {
    if (_testing || !_allowed) return;
    setState(() {
      _testing = true;
      _testMessage = null;
      _error = null;
    });
    try {
      final result = await widget.repository.testProxy(_proxy.text.trim());
      if (!mounted) return;
      setState(
        () => _testMessage =
            '代理可用 · ${result.elapsedMs} 毫秒 · HTTP ${result.status}',
      );
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _reset(String source) async {
    if (_busy || !_allowed) return;
    setState(() => _busy = true);
    try {
      final settings = await widget.repository.setSourceProxyMode(
        source,
        'follow',
      );
      if (mounted) setState(() => _settings = settings);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _modeLabel(String mode) => switch (mode) {
    'direct' => '直连',
    'manual' => '手动代理',
    _ => '自动',
  };

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final overrides = <MapEntry<String, String>>[
      if (settings != null)
        for (final entry in settings.sourceProxyModes.entries)
          if (entry.value == 'proxy' || entry.value == 'direct') entry,
    ];
    final names = {for (final site in widget.store.sources) site.id: site.name};
    return Scaffold(
      appBar: AppBar(
        title: const Text('网络代理'),
        actions: [
          TextButton(
            onPressed: _busy || settings == null || !_allowed ? null : _save,
            child: const Text('保存'),
          ),
        ],
      ),
      body: !_allowed
          ? const StatusPanel(title: '需要管理员权限', message: '请返回后切换管理员。')
          : settings == null
          ? _error == null
                ? const Center(child: CircularProgressIndicator())
                : StatusPanel(title: '无法读取设置', message: _error!, onRetry: _load)
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    if (_busy) const LinearProgressIndicator(),
                    if (settings.warning.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Text(settings.warning),
                      ),
                    if (_vpn)
                      Card(
                        margin: const EdgeInsets.only(bottom: 16),
                        child: const ListTile(
                          leading: Icon(Icons.vpn_lock_outlined),
                          title: Text('检测到系统 VPN'),
                          subtitle: Text(
                            'Clash 等 VPN 会接管未排除的应用。若要让站源里的「直连」真正不进 Clash，请在 Clash 的分应用代理中排除本应用，并在这里填入 Clash 本地端口，例如 http://127.0.0.1:7890。设为「走代理」的站源会走这个端口，设为「直连」的站源则走本机网络。',
                          ),
                        ),
                      ),
                    DropdownButtonFormField<String>(
                      initialValue: _mode,
                      decoration: const InputDecoration(labelText: '默认连接方式'),
                      items: const [
                        DropdownMenuItem(value: 'auto', child: Text('自动')),
                        DropdownMenuItem(value: 'direct', child: Text('直连')),
                        DropdownMenuItem(value: 'manual', child: Text('手动代理')),
                      ],
                      onChanged: _busy
                          ? null
                          : (value) => setState(() => _mode = value ?? 'auto'),
                    ),
                    if (_mode == 'auto')
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          settings.systemProxyStatus.isEmpty
                              ? '未单独设置的站源使用系统静态代理；没有系统代理时直连。'
                              : settings.systemProxyStatus,
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: TextField(
                        controller: _proxy,
                        obscureText: !_showProxy,
                        enableSuggestions: false,
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText: '代理地址',
                          hintText: 'http://127.0.0.1:7890',
                          helperText:
                              '支持 HTTP、HTTPS、SOCKS5。全局选直连时也可以保存，供单个站源使用。仅保存在本机，不进入配置备份。',
                          helperMaxLines: 3,
                          suffixIcon: IconButton(
                            tooltip: _showProxy ? '隐藏代理地址' : '显示代理地址',
                            onPressed: () =>
                                setState(() => _showProxy = !_showProxy),
                            icon: Icon(
                              _showProxy
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final address in const [
                          'http://127.0.0.1:7890',
                          'socks5://127.0.0.1:7890',
                        ])
                          ActionChip(
                            label: Text(address),
                            onPressed: _busy
                                ? null
                                : () => setState(() => _proxy.text = address),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: _busy || _testing ? null : _test,
                        icon: _testing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.network_check),
                        label: const Text('测试连通性'),
                      ),
                    ),
                    if (_testMessage != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(_testMessage!),
                      ),
                    const SizedBox(height: 28),
                    Text(
                      '站源分流',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text('当前默认：${_modeLabel(_mode)}。未单独设置的站源跟随这个默认方式。'),
                    if (overrides.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text('还没有站源单独指定走代理或直连。'),
                      )
                    else
                      for (final entry in overrides)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(names[entry.key] ?? entry.key),
                          subtitle: Text(entry.value == 'proxy' ? '走代理' : '直连'),
                          trailing: TextButton(
                            onPressed: _busy ? null : () => _reset(entry.key),
                            child: const Text('跟随全局'),
                          ),
                        ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () async {
                          await Navigator.push<void>(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => SourcesScreen(
                                repository: widget.repository,
                                store: widget.store,
                              ),
                            ),
                          );
                          if (mounted) await _load();
                        },
                        icon: const Icon(Icons.dns_outlined),
                        label: const Text('去站源管理调整'),
                      ),
                    ),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          _error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
    );
  }
}
