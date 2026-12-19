// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_script_page.dart
// 职责：浏览器「自定义脚本」编辑页：按网站编辑、导入本地 .js、清空并保存。
// 对外入口：BrowserScriptPage(site: 网站键, title: 收藏标题)；保存后 pop(true) 通知调用方。
// 取舍：脚本只在网页的 WebView 中运行，拿不到宿主应用能力；不做语法校验，
//       语法错误由 WebView 自己吞掉，强行校验可能误判合法写法。
//       脚本与网站一一绑定：该网站的任意页面都执行，其它网站不执行。
//       读取失败只允许重试；离页确认未保存内容，导入与保存互斥，避免空草稿误删原文件。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../theme/app_edit_guard.dart';
import 'browser_script_store.dart';

// #region 页面
/// 某个网站的自定义脚本编辑页。
class BrowserScriptPage extends StatefulWidget {
  /// 脚本绑定的网站键（siteKeyOfUrl 的结果，如 ikan76.com）。
  const BrowserScriptPage({
    super.key,
    required this.site,
    this.bookmarkTitle = '',
  });

  /// 该脚本生效的网站（去 www. 的小写主机名）。
  final String site;

  /// 打开入口那条收藏的标题，仅用于说明来源，不参与匹配。
  final String bookmarkTitle;

  /// 创建编辑页状态；脚本文本、保存与「有未保存修改」标记都活在下面那个 State 里。
  @override
  State<BrowserScriptPage> createState() => _BrowserScriptPageState();
}

/// 自定义脚本编辑页的状态：持有编辑框内容与保存状态。
///
/// 只负责读写那一个网站的脚本文件，不校验 JavaScript 语法——
/// 语法错误由 WebView 自己在执行时吞掉，在这里硬校验反而可能误判合法写法。
class _BrowserScriptPageState extends State<BrowserScriptPage> {
  // 编辑框控制器由本页持有，销毁时释放。
  final TextEditingController _script = TextEditingController();
  // 首次读取完成前显示转圈：直接显示空编辑框会让人以为脚本丢了。
  bool _loading = true;
  // 保存中：锁住编辑与按钮，避免重复保存。
  bool _saving = false;
  // 是否有未保存的修改；用来提醒用户「保存了才生效」。
  bool _dirty = false;
  // 已读成功的原文才可作为保存基线，读失败不把空编辑区视为真实文件。
  String _savedScript = '';
  String? _loadError;
  bool _importing = false;

  /// 读成功且没有提交或导入时才可修改，所有入口使用同一判断避免漏锁。
  bool get _canEdit =>
      !_loading && !_saving && !_importing && _loadError == null;

  /// 首帧前开始读取该网站已有的脚本内容。
  @override
  void initState() {
    super.initState();
    _load();
  }

  // 读取该网站已有脚本；没有时为空，用户可粘贴或导入 .js。
  Future<void> _load() async {
    // 重试时先关闭编辑入口，防止旧错误画面背后产生新修改。
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final String content = await BrowserScriptStore.read(widget.site);
      // 读取期间已离页时不再写入已释放的控制器。
      if (!mounted) return;
      // 成功读到的原文建立基线，只有用户后续修改才提示未保存。
      setState(() {
        _savedScript = content;
        _script.text = content;
        _dirty = false;
        _loading = false;
      });
    } catch (error) {
      // 失败保留错误态，不开放空白编辑器，避免保存空文本删除原脚本。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '读取脚本失败，原文件未修改：$error';
      });
    }
  }

  // 保存并返回；调用方收到 true 后重装脚本并刷新。
  Future<void> _saveAndReturn() async {
    // 必须先读成功；导入期间也不能保存尚未确定的内容。
    if (!_canEdit) return;
    final String content = _script.text;
    // 保存前锁住原文，异步写入只使用这一次的快照。
    setState(() => _saving = true);
    try {
      await BrowserScriptStore.save(widget.site, content);
      // 页面仍在才返回成功结果，调用方据此重装脚本。
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (error) {
      // 失败仍留在编辑页，原输入和未保存标记保留以便重试。
      if (!mounted) return;
      setState(() => _saving = false);
      _message('保存失败：$error');
    }
  }

  // 从系统文件选择器导入 .js 文本；取消不改当前内容。
  Future<void> _import() async {
    // 导入与保存互斥，系统选文件期间也不允许第二次导入或清空。
    if (!_canEdit) return;
    // 先关闭编辑入口，文件读取与替换确认期间冻结原草稿。
    setState(() => _importing = true);
    // 文件选择、读取和严格解码共用失败边界，任何一步失败都不改原稿。
    try {
      final PlatformFile? file = await FilePicker.pickFile(
        dialogTitle: '选择用户脚本（.js）',
        type: FileType.custom,
        allowedExtensions: const <String>['js', 'txt'],
      );
      // 用户取消不改编辑区，页面关闭后也不继续读入。
      if (file == null || !mounted) return;
      final BytesBuilder bytes = BytesBuilder(copy: false);
      // 分块读取并约束体积，不为异常大文件持续占用内存。
      await for (final Uint8List chunk in file.readAsByteStream()) {
        // 用户脚本是纯文本，超过 512 KiB 视为异常文件。
        if (bytes.length + chunk.length > 512 * 1024) {
          _message('文件超过 512 KiB，可能选错了文件。');
          return;
        }
        bytes.add(chunk);
      }
      // 脚本必须完整解码；非法字节若被替换成乱码，后续保存会永久改写原代码。
      final String text = utf8.decode(bytes.takeBytes());
      // 文件读取完成后再一次性替换，途中失败保留原输入。
      if (!mounted) return;
      // 导入会整段替换当前草稿，已有内容时先让用户确认，不悄悄丢掉编辑。
      if (text != _script.text && _script.text.trim().isNotEmpty) {
        final bool confirmed = await _confirmReplace(
          '导入将替换当前编辑内容，已保存的脚本暂不受影响。',
        );
        // 弹窗取消或页面退出都不应用刚读取的文件。
        if (!mounted || !confirmed) return;
      }
      // 确认完成才整体替换编辑区，并相对已保存原文重新计算未保存标记。
      setState(() {
        _script.text = text;
        _dirty = text != _savedScript;
      });
      _message('已载入文件内容，点右上角「保存」才会生效。');
    } on FormatException {
      // 编码不合法时保留原草稿，明确要求转成 UTF-8，不能把损坏文本当成已载入。
      if (mounted) _message('文件不是有效的 UTF-8 文本，请转为 UTF-8 后重试；当前内容已保留。');
    } catch (error) {
      // 错误不清空输入，让用户能重新选文件或继续原编辑。
      if (mounted) _message('导入失败：$error');
    } finally {
      // 取消、超限和失败都需要解锁，不能把页面留在永久忙碌状态。
      if (mounted) setState(() => _importing = false);
    }
  }

  /// 替换或清空前统一确认，取消不改变当前草稿；仅用户明确同意才返回 true。
  Future<bool> _confirmReplace(String message) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('替换当前编辑内容？'),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('保留当前内容'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('替换'),
          ),
        ],
      ),
    );
    return mounted && confirmed == true;
  }

  /// 清空编辑区仍需保存才落盘，已有内容时先确认避免误触。
  Future<void> _clear() async {
    // 尚未读成功或正在提交时不能以空白内容覆盖编辑快照。
    if (!_canEdit) return;
    final bool confirmed = await _confirmReplace('清空后需重新输入，已保存的脚本要再保存才会改变。');
    // 取消确认或等待期间离开页面时保持原草稿。
    if (!mounted || !confirmed || !_canEdit) return;
    setState(() {
      _script.clear();
      _dirty = _savedScript.isNotEmpty;
    });
  }

  /// 操作结果只在当前编辑页提示，不把失败当成保存成功关闭页面。
  void _message(String text) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      duration: const Duration(milliseconds: 1800),
      content: Text(text, style: const TextStyle(fontSize: 12)),
    ),
  );

  /// 释放编辑框控制器；它由本 State 创建，必须自己释放。
  @override
  void dispose() {
    _script.dispose();
    super.dispose();
  }

  /// 编辑页布局：顶部说明生效范围，中间整块可编辑文本，底部导入与清空。
  ///
  /// 顶部必须写清「仅对哪个网站生效」，因为脚本是按主机名绑定的，
  /// 用户很容易误以为它像别的浏览器插件一样全局生效。
  /// 保存按钮在读取完成前禁用，避免用空内容覆盖掉已有脚本。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AppEditGuard(
      hasChanges: () => _dirty,
      busy: _saving || _importing,
      message: '脚本修改尚未保存。放弃只关闭当前编辑，网站原有脚本保持不变。',
      child: Scaffold(
        appBar: AppBar(
          title: const Text('自定义脚本'),
          actions: <Widget>[
            // 保存：读取中或保存中禁用，避免用空内容覆盖已有脚本。
            TextButton(
              onPressed: _canEdit ? _saveAndReturn : null,
              child: Text(_saving ? '保存中…' : '保存'),
            ),
          ],
        ),
        body: SafeArea(
          // 加载中只显示转圈；加载完成才给编辑区。
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _loadError != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(_loadError!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _load,
                          icon: const Icon(Icons.refresh),
                          label: const Text('重试读取脚本'),
                        ),
                      ],
                    ),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    // 顶部说明区：让用户确认这份脚本会作用于哪个网站、何时执行。
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          // 第一句：说明作用范围。
                          Text(
                            '仅对下面这个网站的所有页面生效：',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 2),
                          // 站点名：可选中复制，用主色强调。
                          SelectableText(
                            widget.site,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 6),
                          // 执行时机与边界：网页加载前执行、只在 WebView 里、留空停用。
                          Text(
                            '脚本在网页开始加载前执行（只在网页的 WebView 里运行，拿不到应用数据）。'
                            '打开其它网站不会运行这份脚本；留空则停用。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // 脚本编辑区：占满剩余高度，等宽字体便于读 JS。
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: TextField(
                          controller: _script,
                          // 保存中不可编辑，避免写到一半内容又变。
                          enabled: _canEdit,
                          expands: true,
                          maxLines: null,
                          minLines: null,
                          textAlignVertical: TextAlignVertical.top,
                          keyboardType: TextInputType.multiline,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12.5,
                            height: 1.35,
                          ),
                          onChanged: (_) {
                            // 与已读原文比较，撤回原修改后不继续误报未保存。
                            setState(
                              () => _dirty = _script.text != _savedScript,
                            );
                          },
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            hintText: '// 在这里粘贴用户脚本（JavaScript）',
                          ),
                        ),
                      ),
                    ),
                    // 底部工具行：导入 .js、清空、以及未保存提醒。
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          // 从文件导入脚本内容（会替换当前编辑内容）。
                          OutlinedButton.icon(
                            onPressed: _canEdit ? _import : null,
                            icon: const Icon(
                              Icons.file_open_outlined,
                              size: 18,
                            ),
                            label: Text(_importing ? '正在导入…' : '导入 .js'),
                          ),
                          // 清空：内容为空时禁用，避免无意义点击。
                          OutlinedButton.icon(
                            onPressed: !_canEdit || _script.text.isEmpty
                                ? null
                                : _clear,
                            icon: const Icon(Icons.clear_all, size: 18),
                            label: const Text('清空'),
                          ),
                          // 有未保存修改时提示，免得用户直接离开丢内容。
                          if (_dirty)
                            Text(
                              '有未保存的修改',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.error,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
// #endregion
