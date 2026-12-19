// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_script_store.dart
// 职责：浏览器「自定义脚本」的用户文件读写：按网站（hostname）各存一份脚本，保存在应用文档目录的 browser/scripts/ 下。
// 对外入口：siteKeyOfUrl / BrowserScriptStore.read / save / clear / readAll、buildBrowserDocumentStartScript。
// 取舍：脚本不写进安装包、也不放数据库，而是一份纯文本文件；改脚本不需要重新打包。
//       脚本按网站绑定（忽略 www. 前缀）：打开 ikan76.com 的任何页面都运行 ikan76 的脚本，
//       打开其它网站只运行那个网站的脚本，没有脚本就不运行任何站点脚本。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

// #region 网站键
/// 从网址取出网站键：小写主机名、去掉开头的 www.；不是 http(s) 网址时返回空串。
/// 用它做脚本归属，所以同一网站的首页、详情页共用一份脚本。
String siteKeyOfUrl(String? url) {
  if (url == null || url.isEmpty) return '';
  final Uri? uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme) return '';
  final String scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return '';
  String host = uri.host.toLowerCase();
  if (host.startsWith('www.')) host = host.substring(4);
  return host;
}

/// 已保存脚本的站点键与当前页面是否属于同一个网站（按 siteKeyOfUrl 统一规则）。
bool siteMatchesPage(String scriptSite, String? pageUrl) {
  return scriptSite.isNotEmpty && scriptSite == siteKeyOfUrl(pageUrl);
}
// #endregion

// #region 用户脚本文件
/// 浏览器用户脚本的持久化；按网站分文件，保存即整体覆盖对应文件。
class BrowserScriptStore {
  // 纯静态入口，不持有界面状态。
  BrowserScriptStore._();

  // 脚本所在目录：应用文档目录下的 browser/scripts，随应用卸载清除。
  static Future<Directory> _dir({bool create = false}) async {
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory dir = Directory(p.join(docs.path, 'browser', 'scripts'));
    if (create && !dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  // 把网站键映射成文件名：base64url 编码后加 .js。用编码而不是哈希，
  // 保证不同网站不会撞名，也便于用户在文件管理器里认出后缀。
  static String _fileFor(String site) {
    final String encoded = base64Url.encode(utf8.encode(site)).replaceAll('=', '');
    return '$encoded.js';
  }

  /// 某网站对应的文件名（对用户展示用）。
  static String fileForSite(String site) => _fileFor(site);

  /// 该网站是否已保存脚本。
  static Future<bool> has(String site) async {
    final Directory dir = await _dir();
    return File(p.join(dir.path, _fileFor(site))).existsSync();
  }

  /// 读取某网站的脚本；没有文件时返回空串。
  static Future<String> read(String site) async {
    final Directory dir = await _dir();
    final File file = File(p.join(dir.path, _fileFor(site)));
    if (!file.existsSync()) return '';
    // 允许替换字符：手工编辑偶尔会带入非 UTF-8 字节，宁可读出来提示也不崩。
    return utf8.decode(await file.readAsBytes(), allowMalformed: true);
  }

  /// 保存某网站的脚本（整体覆盖）；内容为空时删除该文件，等价于停用。
  static Future<void> save(String site, String script) async {
    final Directory dir = await _dir(create: true);
    final File file = File(p.join(dir.path, _fileFor(site)));
    if (script.trim().isEmpty) {
      if (file.existsSync()) await file.delete();
      return;
    }
    await file.writeAsBytes(utf8.encode(script), flush: true);
  }

  /// 清空某网站的脚本。
  static Future<void> clear(String site) => save(site, '');

  /// 列出所有已存脚本的网站键。
  static Future<List<String>> listSites() async {
    final Directory dir = await _dir();
    if (!dir.existsSync()) return const <String>[];
    final List<String> sites = <String>[];
    for (final FileSystemEntity entity in dir.listSync()) {
      if (entity is! File || !entity.path.endsWith('.js')) continue;
      try {
        final String name = p.basenameWithoutExtension(entity.path);
        final String padded =
            name.padRight(name.length + (4 - name.length % 4) % 4, '=');
        sites.add(utf8.decode(base64Url.decode(padded)));
      } catch (_) {
        // 无法解码的文件名直接跳过，不影响其余记录。
      }
    }
    return sites;
  }

  /// 把旧版的单份脚本（browser/userscript.js）迁移到各自的网站。
  /// 旧版一份脚本对所有网站生效；新版按网站生效。已确认属于 ikan76 的脚本
  /// 迁到 ikan76.com，其它旧脚本不猜归属，保留原文件但不再注入。
  static Future<void> _migrateLegacy() async {
    final Directory docs = await getApplicationDocumentsDirectory();
    final File legacy = File(p.join(docs.path, 'browser', 'userscript.js'));
    if (!legacy.existsSync()) return;
    final String content = utf8.decode(
      await legacy.readAsBytes(),
      allowMalformed: true,
    );
    if (content.trim().isNotEmpty &&
        (content.contains('ikan76') || content.contains('__ikan76Guard'))) {
      final Directory dir = await _dir(create: true);
      final File target = File(p.join(dir.path, _fileFor('ikan76.com')));
      // 仅在还没有新版脚本时迁移，不覆盖用户后来改过的内容。
      if (!target.existsSync()) await target.writeAsBytes(utf8.encode(content));
    }
  }

  /// 读取全部已保存脚本：网站键 → 脚本内容。没有脚本时返回空表。
  /// 某个文件损坏只跳过它，不连累其它网站的脚本。
  static Future<Map<String, String>> readAll() async {
    await _migrateLegacy();
    final Map<String, String> result = <String, String>{};
    for (final String site in await listSites()) {
      try {
        final String script = await read(site);
        if (script.trim().isNotEmpty) result[site] = script;
      } catch (_) {
        // 单个脚本读不出来时直接跳过，其余脚本照常生效。
      }
    }
    return result;
  }
}

// ── 生成按网站分发的「文档开始」脚本 ──────────────────────────
/// 把通用影子树补丁与各网站的脚本合成一份文档开始脚本：
/// - 通用补丁对所有网页生效（让元素屏蔽能进 closed shadow root）；
/// - 每个用户脚本只在当前页面的主机名（去掉 www.）与该网站一致时执行，
///   所以打开 ikan76.com 的任意页面会运行 ikan76 的脚本，打开 bing 不运行它，
///   bing 有自己的脚本就只运行 bing 的。
/// 用 location.hostname 自检而不是靠导航回调控制：文档开始脚本只在页面脚本
/// 运行前执行，此时改注册时机已经来不及，自检最稳；离开网站页面卸载后脚本自然停止。
String buildBrowserDocumentStartScript(
  String genericPatch,
  Map<String, String> scripts,
) {
  final StringBuffer out = StringBuffer(genericPatch);
  out.writeln();
  out.writeln(';');
  out.writeln('(function () {');
  // 与 Dart 的 siteKeyOfUrl 保持同一规则，避免两边判断不一致。
  out.writeln('  function __mingypSite() {');
  out.writeln('    try {');
  out.writeln("      var h = String(location.hostname || '').toLowerCase();");
  out.writeln("      return h.indexOf('www.') === 0 ? h.slice(4) : h;");
  out.writeln("    } catch (e) { return ''; }");
  out.writeln('  }');
  out.writeln('  var __mingypHost = __mingypSite();');
  // 每个网站单独包一层函数作用域，脚本里的 var/function 不会互相污染；
  // 用 try 包住是防止某个脚本运行时报错影响其它网站的脚本。
  for (final MapEntry<String, String> entry in scripts.entries) {
    final String script = entry.value.trim();
    if (script.isEmpty) continue;
    out.writeln('  (function () {');
    out.writeln('    if (__mingypHost !== ${jsonEncode(entry.key)}) return;');
    out.writeln('    try {');
    out.writeln(script);
    out.writeln('    } catch (e) {}');
    out.writeln('  })();');
  }
  out.writeln('})();');
  return out.toString();
}
// #endregion
