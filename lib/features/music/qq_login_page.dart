// ─────────────────────────────────────────────────────────────
// 文件：lib/features/music/qq_login_page.dart
// 职责：QQ 音乐登录页——内嵌 WebView 打开 y.qq.com 供用户登录并自动提取 Cookie，
//       同时提供「手动粘贴 Cookie」兜底，处理 QQ 风控或网页取 Cookie 不全的情况。
// 对外入口：QqLoginPage（Navigator.push 返回 Future<String?>，成功时返回整理后的 Cookie 串）。
// 取舍：提取到 Cookie 后由用户确认再返回，不在页面加载时自动 pop（避免沿用旧账号直接关页）；
//       退出登录/取消不清全局 WebView Cookie，避免影响内置浏览器里其它 QQ 网页的登录状态。
// ─────────────────────────────────────────────────────────────

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'qq_music_domain.dart';

/// QQ 音乐登录页；支持网页登录自动提取与手动粘贴两种模式。
class QqLoginPage extends StatefulWidget {
  /// 构造登录页；无需初始参数。
  const QqLoginPage({super.key});

  /// 创建页面状态。
  @override
  State<QqLoginPage> createState() => _QqLoginPageState();
}

/// 登录页状态：持有 WebView 控制器、手动粘贴文本与最近检测到的网页 Cookie。
class _QqLoginPageState extends State<QqLoginPage> {
  /// 内嵌网页控制器。
  late final WebViewController _webController;

  /// 跨域读取 Cookie 的 Android CookieManager 封装。
  final WebViewCookieManager _cookieManager = WebViewCookieManager();

  /// 手动粘贴输入框控制器。
  final TextEditingController _pasteController = TextEditingController();

  /// 网页加载进度（0~100），仅用于顶部细进度条显示。
  int _progress = 0;

  /// 当前是否处于「手动粘贴」模式；false 表示内嵌网页登录模式。
  bool _manualMode = false;

  /// 最近一次从网页自动检测到的有效 Cookie 串；未检测到为 null。
  String? _detectedCookie;

  /// 检测到 Cookie 对应的展示文案（如 `QQ 12345`）。
  String? _detectedLabel;

  /// 自动读取 Cookie 期间防止 onPageFinished 与按钮点击并发重入。
  bool _readingCookies = false;

  /// 用户正在主动确认使用网页登录态；与普通后台检测区分提示。
  bool _confirmingFromWeb = false;

  /// 页面创建时初始化 WebView 并加载 QQ 音乐首页。
  @override
  void initState() {
    super.initState();
    _webController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (int progress) {
            // 页面已销毁时不回调 setState。
            if (!mounted) return;
            setState(() => _progress = progress);
          },
          onPageFinished: (String url) {
            // 页面加载完成后后台静默刷新一次 Cookie 检测结果，不自动关闭登录页。
            unawaited(_collectWebCookies(showFailureToast: false));
          },
        ),
      )
      ..loadRequest(Uri.parse('https://y.qq.com/'));
    // 若打开前 WebView 已有登录 Cookie（例如刚退出音乐登录但保留网页会话），立即刷新提示条。
    unawaited(_collectWebCookies(showFailureToast: false));
  }

  /// 销毁时释放输入框控制器；WebView 自身随 Widget 树卸载释放。
  @override
  void dispose() {
    _pasteController.dispose();
    super.dispose();
  }

  /// 从多个 QQ 相关域名汇总 Cookie（CookieManager 对 `.qq.com` 域 Cookie 需按具体 URL 查询）。
  ///
  /// 找到有效 `qqmusic_key`/`qm_keyst` 时更新 `_detectedCookie`；[showFailureToast] 控制失败是否弹提示。
  Future<void> _collectWebCookies({required bool showFailureToast}) async {
    // 防重入：上一次读取尚未结束时直接返回。
    if (_readingCookies) return;
    _readingCookies = true;
    try {
      final Map<String, String> merged = <String, String>{};
      // 只针对 QQ 音乐及其登录域查询 Cookie，避免把无关站点 Cookie 混进来。
      final List<Uri> urls = <Uri>[
        Uri.parse('https://y.qq.com/'),
        Uri.parse('https://u.y.qq.com/'),
        Uri.parse('https://c.y.qq.com/'),
        Uri.parse('https://www.qq.com/'),
        Uri.parse('https://ptlogin2.qq.com/'),
      ];
      // 逐个 URL 查询系统 CookieManager 并按键名合并去重。
      for (final Uri url in urls) {
        final List<WebViewCookie> cookies = await _cookieManager.getCookies(
          domain: url,
        );
        // 逐个合并非空 Cookie 键值。
        for (final WebViewCookie cookie in cookies) {
          final String name = cookie.name.trim();
          if (name.isEmpty) continue;
          merged[name] = cookie.value.trim();
        }
      }
      final bool usable = isQqLoginCookie(merged);
      final String serialized = usable ? serializeCookieMap(merged) : '';
      final String label = usable ? qqCookieDisplayLabel(merged) : '';
      // 异步回来后页面可能已关闭，先检查 mounted 再更新界面。
      if (!mounted) return;
      setState(() {
        _detectedCookie = usable ? serialized : null;
        _detectedLabel = usable ? label : null;
      });
      // 用户主动点「获取登录态」时，失败要明确弹原因，成功则直接返回结果。
      if (usable && _confirmingFromWeb) {
        Navigator.of(context).pop(serialized);
        return;
      }
      if (!usable && showFailureToast) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('还没检测到 qqmusic_key 登录凭证：请确认已在下方网页登录完成，或改用「手动粘贴」。'),
          ),
        );
      }
    } catch (error) {
      // CookieManager 查询失败时仅提示用户改用粘贴兜底，不让页面崩溃。
      if (mounted && showFailureToast) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('读取网页 Cookie 失败：$error')));
      }
    } finally {
      // 无论成功失败或已 pop，都解除读取锁并复位主动确认标记。
      _readingCookies = false;
      _confirmingFromWeb = false;
    }
  }

  /// 用户在网页模式点击「使用网页登录态」：优先用刚检测到的结果，或再同步读取一次。
  Future<void> _useWebCookie() async {
    // 已有读取任务进行中时不重复触发，避免确认标记在延迟回调里残留。
    if (_readingCookies) return;
    // 已有新鲜检测结果直接带回，省去再次跨域读取的等待。
    final String? cached = _detectedCookie;
    if (cached != null) {
      Navigator.of(context).pop(cached);
      return;
    }
    _confirmingFromWeb = true;
    await _collectWebCookies(showFailureToast: true);
  }

  /// 手动粘贴模式确认：解析文本、校验 qqmusic_key 后 pop 返回 Cookie 串。
  void _usePastedCookie() {
    final Map<String, String> parsed = parseCookieHeader(_pasteController.text);
    // 缺少核心登录键时不返回页面，提示用户检查是否复制完整。
    if (!isQqLoginCookie(parsed)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('这段文本里没找到有效的 qqmusic_key（或 qm_keyst），请复制完整 Cookie 后重试。'),
        ),
      );
      return;
    }
    Navigator.of(context).pop(serializeCookieMap(parsed));
  }

  /// 切换「网页登录 / 手动粘贴」两种模式。
  void _switchMode(bool manual) {
    // 重复点同一个模式不重建状态。
    if (_manualMode == manual) return;
    setState(() {
      _manualMode = manual;
      // 切回网页模式时顺手再同步一次 Cookie，覆盖手动粘贴前刚登录的新状态。
      if (!manual) unawaited(_collectWebCookies(showFailureToast: false));
    });
  }

  /// 页面整体布局：模式切换、顶部提示与主体（网页或粘贴框）。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('登录 QQ 音乐'),
        bottom: _manualMode || _progress >= 100
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(
                  minHeight: 2,
                  value: _progress > 0 ? _progress / 100.0 : null,
                ),
              ),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: SegmentedButton<bool>(
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(
                  value: false,
                  icon: Icon(Icons.language),
                  label: Text('网页登录'),
                ),
                ButtonSegment<bool>(
                  value: true,
                  icon: Icon(Icons.content_paste),
                  label: Text('手动粘贴 Cookie'),
                ),
              ],
              selected: <bool>{_manualMode},
              onSelectionChanged: (Set<bool> values) =>
                  _switchMode(values.first),
            ),
          ),
          Expanded(
            // 两种模式用条件分支挂载，切到手动粘贴时隐藏 WebView 避免遮挡键盘。
            child: _manualMode ? _buildManualPane(theme) : _buildWebPane(theme),
          ),
        ],
      ),
    );
  }

  /// 网页登录主体：提示条 + WebView + 底部确认按钮。
  Widget _buildWebPane(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(child: WebViewWidget(controller: _webController)),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  _detectedCookie != null
                      ? '已检测到网页登录态：${_detectedLabel ?? ''}。确认无误后点下方按钮使用。'
                      : '请在上方网页完成 QQ 登录；若遇验证码/风控无法登录，可切到「手动粘贴 Cookie」。Cookie 只存本机并随本机备份保存。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _detectedCookie != null
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _readingCookies
                            ? null
                            : () => unawaited(
                                _collectWebCookies(showFailureToast: true),
                              ),
                        child: Text(_readingCookies ? '读取中…' : '重新检测'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        onPressed: () => unawaited(_useWebCookie()),
                        icon: const Icon(Icons.check),
                        label: const Text('使用网页登录态'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 手动粘贴主体：说明文字、多行输入框与确认按钮。
  Widget _buildManualPane(ThemeData theme) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text('手动粘贴 Cookie 说明', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          '1. 在电脑浏览器打开并登录 https://y.qq.com/\n'
          '2. 按 F12 打开开发者工具 → Network（网络）→ 刷新页面并点任意请求\n'
          '3. 在 Request Headers 里复制整行 Cookie 值粘贴到下方\n'
          '内容需包含 qqmusic_key（新版也可能是 qm_keyst）和 uin。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _pasteController,
          maxLines: 6,
          minLines: 4,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: '粘贴 Cookie 或整行 Cookie: ...',
            hintText: 'qqmusic_key=...; uin=o0...; ...',
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: _usePastedCookie,
          icon: const Icon(Icons.login),
          label: const Text('使用这段 Cookie'),
        ),
        const SizedBox(height: 12),
        Text(
          '提示：Cookie 保存在应用私有 music.db 的偏好表里，会随本机备份包一起导出；退出登录只会删除这份快照。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.outline,
          ),
        ),
      ],
    );
  }
}
