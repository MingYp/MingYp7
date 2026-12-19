// ─────────────────────────────────────────────────────────────
// 职责：从已安装且有启动入口的 App 中选择签到目标，支持名称搜索与读取重试。
// 对外入口：showCheckinAppPicker；只返回选择结果，不打开 App、不写签到或项目。
// 取舍：列表使用通用图标避免加载整批应用图标；包名仅作为身份副文字不可编辑；
//       搜索控制器由弹窗 State 释放，取消或读取失败不改变编辑器原有选择。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'checkin_apps.dart';

// #region 对外选择入口
/// 打开 App 选择弹窗；取消返回 null，调用方须保留此前选择。
Future<CheckinApp?> showCheckinAppPicker(
  BuildContext context, {
  String? selectedPackage,
}) => showDialog<CheckinApp>(
  context: context,
  builder: (BuildContext context) =>
      _CheckinAppPickerDialog(selectedPackage: selectedPackage),
);
// #endregion

// #region 异步列表与有生命周期的搜索
class _CheckinAppPickerDialog extends StatefulWidget {
  const _CheckinAppPickerDialog({this.selectedPackage});

  // 包名只用于识别已有选择，不作为可以手填的新目标。
  final String? selectedPackage;

  /// 创建应用选择弹窗状态；应用列表与搜索词都活在下面那个 State 里。
  @override
  State<_CheckinAppPickerDialog> createState() =>
      _CheckinAppPickerDialogState();
}

/// 可启动应用选择弹窗的状态：读取应用列表、本地过滤并返回选中的那个。
///
/// 两条边界：包名只用于识别已有选择，**不允许手填**；
/// 读取期间与选定期各有一把锁，避免重复请求与连点重复提交。
class _CheckinAppPickerDialogState extends State<_CheckinAppPickerDialog> {
  final TextEditingController _searchController = TextEditingController();
  List<CheckinApp> _apps = <CheckinApp>[];
  String _query = '';
  String? _error;
  // 读取互斥避免重试请求覆盖新列表，退场锁防止连点重复提交选择。
  bool _loading = false;
  bool _closing = false;

  /// 首帧后立刻读取可启动应用列表。
  @override
  void initState() {
    super.initState();
    unawaited(_loadApps());
  }

  /// 释放搜索控制器；由本 State 创建，必须自己释放。
  @override
  void dispose() {
    // 由弹窗卸载统一释放，避免 showDialog 返回时退场动画仍访问控制器。
    _searchController.dispose();
    super.dispose();
  }

  /// 读取可启动的应用并按「名称 → 包名」排序。
  ///
  /// 重名应用用包名作次序与可见身份区分：
  /// 只按名字排会让同名项的先后不稳定，每次打开可能不一样。
  Future<void> _loadApps() async {
    // 已有读取在途时不重复发起。
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<CheckinApp> apps = await CheckinApps.listLaunchableApps();
      if (!mounted) return;
      // 排序副本不污染平台结果；同名应用用包名作稳定次序和可见身份区分。
      final List<CheckinApp> sorted = List<CheckinApp>.of(apps)
        ..sort((CheckinApp a, CheckinApp b) {
          // 先按名称（忽略大小写）比较；同名时退回比较包名。
          final int byName = a.name.toLowerCase().compareTo(
            b.name.toLowerCase(),
          );
          return byName == 0 ? a.packageName.compareTo(b.packageName) : byName;
        });
      setState(() => _apps = sorted);
    } on PlatformException catch (error) {
      // 平台错误转成可读文案，页面已销毁时不再 setState。
      if (mounted) {
        setState(() => _error = error.message ?? '无法读取可启动应用，请重试。');
      }
    } catch (error) {
      if (mounted) setState(() => _error = '读取应用列表失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 选定一个应用并关闭弹窗；关闭过程中忽略重复点击。
  void _select(CheckinApp app) {
    if (_closing) return;
    setState(() => _closing = true);
    Navigator.pop(context, app);
  }
  // #endregion

  // #region 有界搜索结果与当前目标提示
  @override
  Widget build(BuildContext context) {
    // 搜索在本地完成：按名称（忽略大小写）过滤已读取的应用列表。
    final String query = _query.trim().toLowerCase();
    final List<CheckinApp> visible = _apps
        .where((CheckinApp app) => app.name.toLowerCase().contains(query))
        .toList();
    // 原目标已卸载/不可启动：读完后要单独提示，取消仍保留原设置。
    final bool previousMissing =
        widget.selectedPackage != null &&
        !_apps.any(
          (CheckinApp app) => app.packageName == widget.selectedPackage,
        );
    return AlertDialog(
      title: const Text('选择目标 App'),
      content: SizedBox(
        // 固定宽 480、高为屏高 58%：搜索框与列表都能完整显示。
        width: 480,
        height: MediaQuery.sizeOf(context).height * 0.58,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 顶部口径：只列可启动的应用，选择不打开也不自动打卡。
            const Text('仅列出已安装且有启动入口的应用。选择不会立即打开，也不会自动打卡。'),
            const SizedBox(height: 12),
            // 搜索框：输入即过滤；有内容时右侧出现清空按钮。
            TextField(
              controller: _searchController,
              enabled: !_closing,
              decoration: InputDecoration(
                labelText: '搜索 App 名称',
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空搜索',
                        onPressed: _closing
                            ? null
                            : () {
                                // 同时清控制器与状态里的关键词。
                                _searchController.clear();
                                setState(() => _query = '');
                              },
                        icon: const Icon(Icons.clear),
                      ),
              ),
              onChanged: (String query) => setState(() => _query = query),
            ),
            // 原目标缺失提示：只在加载成功、无错误且有原选择时显示。
            if (!_loading && _error == null && previousMissing)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  '原目标未出现在可启动列表中，可重新选择；取消会保留原设置。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            const SizedBox(height: 8),
            Expanded(
              // 四种正文：加载中 / 读取失败（可重试）/ 空结果 / 应用列表。
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? Center(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(_error!, textAlign: TextAlign.center),
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              // 重试：关闭过程中禁用，避免重复发起。
                              onPressed: _closing ? null : _loadApps,
                              icon: const Icon(Icons.refresh),
                              label: const Text('重试读取'),
                            ),
                          ],
                        ),
                      ),
                    )
                  // 空结果区分两种：一个应用都没读到，还是搜索没匹配上。
                  : visible.isEmpty
                  ? Center(
                      child: Text(
                        _apps.isEmpty ? '没有可启动的已安装 App' : '没有匹配此名称的 App',
                      ),
                    )
                  : ListView.builder(
                      itemCount: visible.length,
                    itemBuilder: (BuildContext context, int index) {
                      final CheckinApp app = visible[index];
                      // 当前已选的应用高亮，并带一个对勾。
                      final bool selected =
                          app.packageName == widget.selectedPackage;
                      return ListTile(
                        // 关闭过程中禁用所有行，避免连点产生两次选择。
                        enabled: !_closing,
                          selected: selected,
                          leading: const Icon(Icons.apps),
                          title: Text(
                            app.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            app.packageName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        trailing: selected
                            // 已选标记：对勾 + tooltip，读屏也能识别。
                            ? const Tooltip(
                                  message: '当前已选目标',
                                  child: Icon(Icons.check_circle),
                                )
                            : null,
                        // 点击即选定并关闭弹窗。
                        onTap: () => _select(app),
                        );
                      },
                    ),
            ),
          ],
        ),
    ),
    actions: <Widget>[
      // 取消：关闭并回传 null，调用方据此保留原选择。
      TextButton(
          onPressed: _closing ? null : () => Navigator.pop(context),
          child: const Text('取消，保留原选择'),
        ),
      ],
    );
  }
  // #endregion
}
