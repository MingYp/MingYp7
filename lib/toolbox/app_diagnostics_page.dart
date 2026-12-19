// 职责：集中展示提醒、听书、后台宿主与最近固定错误代码，并显式复制摘要。
// 对外入口：AppDiagnosticsPage；只读，无自动修复和权限申请副作用。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/app_diagnostics.dart';

/// 设置页的只读诊断入口，离页不结束任何原有后台会话。
class AppDiagnosticsPage extends StatefulWidget {
  /// 页面内部按需查询，不要求工具箱提前初始化所有功能。
  const AppDiagnosticsPage({super.key});

  /// 采集和复制互斥，避免用户复制半份正在更新的摘要。
  @override
  State<AppDiagnosticsPage> createState() => _AppDiagnosticsPageState();
}

class _AppDiagnosticsPageState extends State<AppDiagnosticsPage> {
  String? _summary, _error;
  bool _busy = true;

  /// 首次进入才查询，不增加普通首页启动负担。
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// 失败保留上次文本并注明过时，新采集完成后才替换整份摘要。
  Future<void> _load() async {
    // 更新开始即禁用复制，旧结果不能被当作当前权限状态。
    setState(() {
      _busy = true;
      _error = null;
    });
    // 读取诊断独立容错，保留上次摘要供核对但禁用复制。
    try {
      final summary = await AppDiagnostics.read();
      // 仅对仍在的页面发布完整摘要，避免后台结果访问旧上下文。
      if (mounted) setState(() => _summary = summary);
    } // 读取失败明确说明下方可能是旧结果，不能冒充最新系统状态。
    catch (_) {
      // 不把平台异常详情插入可复制内容，用户可以主动重试。
      if (mounted) setState(() => _error = '本次诊断读取失败；下方如有内容为上次结果，请刷新后再复制。');
    } finally {
      // 读取结束释放锁，失败后仍可手动刷新。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 仅用户点按钮才写剪贴板，成功提示与实际复制结果一致。
  Future<void> _copy() async {
    // 错误、忙碌或无摘要时不能复制过期内容。
    if (_busy || _error != null || _summary == null) return;
    // 用户主动复制才写剪贴板，失败仍保留可选中的文字。
    try {
      await Clipboard.setData(ClipboardData(text: _summary!));
      // 复制成功提示只属于当前页，不在后台弹出过期反馈。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已复制诊断摘要')));
    } // 剪贴板不可用时提供选字途径，诊断内容仍可阅读。
    catch (_) {
      // 剪贴板失败不改动摘要，允许用户重试或选字复制。
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('复制失败，可选中文字后复制')));
    }
  }

  /// 页面只呈现文本与两个明确动作，不把打开设置页误报为已授权。
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('提醒与听书状态'),
      actions: <Widget>[
        IconButton(
          tooltip: '刷新状态',
          onPressed: _busy ? null : _load,
          icon: const Icon(Icons.refresh),
        ),
        IconButton(
          tooltip: '复制摘要',
          onPressed: _busy || _error != null || _summary == null ? null : _copy,
          icon: const Icon(Icons.copy),
        ),
      ],
    ),
    body: Column(
      children: <Widget>[
        // 查询期间显示进度，避免用户将旧摘要误认为新结果。
        if (_busy) const LinearProgressIndicator(),
        // 读取错误固定展示，需刷新成功后再复制摘要。
        if (_error != null)
          Padding(padding: const EdgeInsets.all(16), child: Text(_error!)),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SelectableText(_summary ?? '正在读取系统资格和离线声音，请稍候…'),
          ),
        ),
      ],
    ),
  );
}
