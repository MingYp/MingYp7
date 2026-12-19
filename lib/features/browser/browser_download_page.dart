// 职责：用户确认后的流式网页文件下载、进度、取消、失败重试与SAF另存；入口BrowserDownloadPage。
// 取舍：Dart处理网络和会话状态，原生仅取同网址Cookie和流式保存；不下载blob/data，不自动打开文件。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'browser_download_history.dart';

/// 一次请求一页，离开活动传输页前必须明确取消，缓存不会被当成正式保存文件。
class BrowserDownloadPage extends StatefulWidget {
  /// 网址来自WebView下载回调，真正联网要等本页用户点击开始。
  const BrowserDownloadPage({super.key, required this.url});
  final String url;

  /// 传输状态独立于网页加载状态，不让重定向回调提前释放下载锁。
  @override
  State<BrowserDownloadPage> createState() => _BrowserDownloadPageState();
}

class _BrowserDownloadPageState extends State<BrowserDownloadPage> {
  static const _documents = MethodChannel(
    'com.love.mingyp/browser_download_documents',
  );
  HttpClient? _client;
  Directory? _staging;
  bool _running = false, _saving = false, _done = false, _cancelled = false;
  int _received = 0, _length = -1;
  String _name = 'download', _status = '尚未开始；请核对网址后点击下载';
  DateTime? _lastPaint;
  int? _historyId;
  String? _historyError;

  /// 文件结果与清单写入分开反馈，清单失败不能把实际另存成功误报为文件失败。
  Future<void> _record(String status) async {
    final id = _historyId;
    // 尚未成功建立本次清单身份时不尝试更新其他记录。
    if (id == null) return;
    // 清单写入独立捕获异常，记录失败不能推翻实际文件结果。
    try {
      await BrowserDownloadHistory.finish(
        id,
        status: status,
        name: _name,
        received: _received,
        total: _length,
      );
      // 后续重试同步已成功时移除旧清单错误，不能继续提示已失效的失败状态。
      if (mounted && _historyError != null) {
        // 只清清单同步反馈，真实传输和另存结果仍由各自流程显示。
        setState(() => _historyError = null);
      }
    } catch (_) {
      // 不回显原始网络头或平台异常，清单可能仍停留上一次状态需如实说明。
      if (mounted)
        // 单独标明清单未同步，保留上方真实传输或保存状态。
        setState(() => _historyError = '文件操作结果如上，但下载清单更新失败，记录状态可能未同步');
    }
  }

  /// 只接受明确的HTTP(S)地址，每次重定向也必须重新通过同一检查。
  Uri _httpUri(String url) {
    final uri = Uri.parse(url);
    // 本地/脚本/临时blob等协议没有通用GET文件语义，拒绝冒充下载成功。
    if (!['http', 'https'].contains(uri.scheme.toLowerCase()) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty)
      throw const FormatException('只支持HTTP(S)文件下载，请用原网页提供的普通下载链接');
    return uri;
  }

  /// 文件名只作系统保存器建议，不解释为私有目录路径。
  String _fileName(Uri uri, String? disposition) {
    final match = RegExp(
      r'filename\s*=\s*"?([^";]+)',
      caseSensitive: false,
    ).firstMatch(disposition ?? '');
    final raw =
        match?.group(1) ??
        (uri.pathSegments.isEmpty ? 'download' : uri.pathSegments.last);
    final clean = raw.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    return clean.isEmpty
        ? 'download'
        : String.fromCharCodes(clean.runes.take(180));
  }

  /// 重试从头获取完整文件，不声称断点续传或在应用被强停后继续。
  Future<void> _start() async {
    // 传输和保存互斥，只有本页显式点击才能开始新的网络请求。
    if (_running || _saving) return;
    // 新请求一次性清空旧进度与完成资格，重试不会沿用上一份半文件的显示状态。
    setState(() {
      _running = true;
      _done = false;
      _cancelled = false;
      _received = 0;
      _length = -1;
      _historyId = null;
      _historyError = null;
      _status = '正在连接…';
    });
    HttpClient? client;
    // 确认后从合法网址建记录再联网，准备失败与网络失败一起收尾。
    try {
      final originalUri = _httpUri(widget.url);
      _name = _fileName(originalUri, null);
      // 明确开始才建记录，打开确认页或取消确认不会制造一次下载记录。
      _historyId = await BrowserDownloadHistory.begin(widget.url, _name);
      // 先清理上次失败缓存，路径对象始终由本页持有，不接收网页提供的文件路径。
      // 上次缓存未能清掉时停止新下载，避免覆盖本页唯一的清理依据。
      if (!await _clearStage()) throw const FileSystemException('旧下载缓存尚未清理');
      final root = Directory(
        p.join((await getTemporaryDirectory()).path, 'browser_downloads'),
      );
      await root.create(recursive: true);
      _staging = await root.createTemp('download_');
      client = HttpClient()
        ..autoUncompress = false
        ..connectionTimeout = const Duration(seconds: 30);
      _client = client;
      var uri = _httpUri(widget.url);
      HttpClientResponse? response;
      // 每次跳转按新目标查询Cookie，不把原站登录头转发给另一个站。
      for (int redirects = 0; redirects <= 10; redirects++) {
        // 等待平台或网络期间取消必须在下一个请求前生效。
        if (_cancelled) throw const HttpException('已取消');
        final headers = await _documents.invokeMapMethod<String, Object?>(
          'headers',
          {'url': uri.toString()},
        );
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.headers.set(
          HttpHeaders.userAgentHeader,
          headers?['userAgent'] as String? ?? 'MingYp',
        );
        final cookie = headers?['cookie'] as String? ?? '';
        // 仅为当前目标附带其所属Cookie，不写进下载缓存、错误消息或备份。
        if (cookie.isNotEmpty)
          request.headers.set(HttpHeaders.cookieHeader, cookie);
        response = await request.close().timeout(const Duration(seconds: 60));
        // 常规HTTP跳转明确跟随，下载仍限定在HTTP(S)并拒绝安全协议降级。
        if ([301, 302, 303, 307, 308].contains(response.statusCode)) {
          final target = response.headers.value(HttpHeaders.locationHeader);
          // 缺失地址或跳转过多不能退化成下载一份错误页。
          if (target == null || redirects == 10)
            throw const HttpException('下载重定向无效或过多');
          final next = _httpUri(uri.resolve(target).toString());
          // 不把HTTPS下载悄悄降到明文传输，用户可回原网页检查链接。
          if (uri.scheme == 'https' && next.scheme == 'http')
            throw const HttpException('下载跳转到HTTP，请回原网页检查');
          await response.drain<void>();
          uri = next;
          continue;
        }
        break;
      }
      // 仅完整成功响应可作为文件下载，不把404/登录错误等响应伪报为完成。
      if (response == null || response.statusCode != 200)
        throw HttpException('网站返回HTTP ${response?.statusCode ?? '错误'}');
      _length = response.contentLength;
      _name = _fileName(uri, response.headers.value('content-disposition'));
      final sink = File(p.join(_staging!.path, 'payload')).openWrite();
      // 所有写入都等待背压，使用分块流保持固定缓冲而非整文件字节数组。
      try {
        // 按网络分块等待写盘，限制内存占用并让取消与超时在读取边界生效。
        await for (final chunk in response.timeout(
          const Duration(seconds: 60),
        )) {
          // 取消立即中断读取，临时半文件随后清理，不能当作可另存的完成结果。
          if (_cancelled) throw const HttpException('已取消');
          sink.add(chunk);
          await sink.flush();
          _received += chunk.length;
          final now = DateTime.now();
          // 进度刷新限频，避免高速传输每个网络块都触发整个页面重建。
          if (mounted &&
              (_lastPaint == null ||
                  now.difference(_lastPaint!).inMilliseconds >= 150)) {
            _lastPaint = now;
            // 节流条件满足后同步进度文字，让累计字节与本帧状态同时可见。
            setState(() => _status = '正在下载…');
          }
        }
      } finally {
        // 成功、取消、磁盘或网络失败都关闭句柄，重试才可清理旧缓存。
        await sink.close();
      }
      // 已知长度必须完全一致，网络提前EOF不能被当成完整文件。
      if (_cancelled || (_length >= 0 && _received != _length))
        throw const HttpException('下载已取消或文件长度不完整');
      // 完整缓存就绪后开放系统另存，真正外部保存成功另行反馈。
      if (mounted)
        // 只有响应完整且长度核对通过才开放另存，缓存完成与外部保存分开反馈。
        setState(() {
          _done = true;
          _status = '下载完成，尚未保存到你选择的位置';
        });
      await _record('downloaded');
    } catch (_) {
      // 失败不回显Cookie或原始异常，保留明确的重试入口。
      if (mounted)
        // 失败统一撤掉完成资格，取消和异常分别说明，避免半文件进入保存器。
        setState(() {
          _done = false;
          _status = _cancelled ? '下载已取消，可从头重试' : '下载未完成，请检查网络、链接和可用空间后重试';
        });
      final cleared = await _clearStage();
      // 清理失败如实提示，保留独占目录身份供下次重试，不抛出未处理异步异常。
      if (!cleared && mounted) {
        // 清理失败保留重试提示，让用户知道本次缓存仍可能占用空间。
        setState(() => _status = '下载未完成，临时缓存清理失败；请重试或稍后清理应用缓存');
      }
      await _record(_cancelled ? 'cancelled' : 'failed');
    } finally {
      // 所有退出路径都关闭本页客户端，避免取消后连接残留或下次重试复用半请求。
      client?.close(force: true);
      _client = null;
      // 传输结束后恢复按钮资格，失败从头重试而非误称续传。
      if (mounted) setState(() => _running = false);
    }
  }

  /// 用户取消只终止本页请求，不改变原网页或其他标签的网络活动。
  void _cancel() {
    _cancelled = true;
    _client?.close(force: true);
    // 取消先呈现收尾状态，等待请求与文件句柄真正关闭后才重新启用下载。
    setState(() => _status = '正在取消下载…');
  }

  /// 完成文件通过SAF流式另存，取消保存仍可重选位置，不重新联网下载。
  Future<void> _save() async {
    // 只允许真正完整的本次缓存进入系统保存器。
    if (!_done || _running || _saving || _staging == null) return;
    // 另存开始即冻结重复操作，防止同一缓存同时打开多个系统保存器。
    setState(() => _saving = true);
    // 系统选位和文件复制都可能失败，统一等待平台最终结果后再反馈。
    try {
      final uri = await _documents.invokeMethod<String>('save', {
        'path': p.join(_staging!.path, 'payload'),
        'name': _name,
      });
      // 只有系统提供方完整写出后才标另存成功，取消保留已传输完成状态。
      if (uri != null) await _record('saved');
      // 选择器取消不等于保存完成，原缓存仍由本页持有可再次另存。
      if (mounted)
        // 按实际返回区分取消和完整保存，不把选择了位置等同于已经写完文件。
        setState(
          () => _status = uri == null ? '已取消另存，完整下载仍可重新选择位置' : '文件已完整保存到所选位置',
        );
    } catch (_) {
      // 提供方可能留下半文件，不能虚报保存成功或删除用户选位中的文件。
      if (mounted) setState(() => _status = '保存未完成，目标可能留下不完整文件；完整缓存可重新另存');
    } finally {
      // 未关闭页面才释放保存锁，写出期间返回始终被阻止。
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 只清理本页创建的独占缓存，不删除系统保存器已写出的文件。
  Future<bool> _clearStage() async {
    final stage = _staging;
    // 尚无临时目录时无需触碰文件系统，普通取消仍可立即结束。
    if (stage == null) return true;
    // 所有删除目标均为createTemp返回的精确对象，仍核对固定父目录和前缀。
    if (p.basename(p.dirname(stage.path)) != 'browser_downloads' ||
        !p.basename(stage.path).startsWith('download_'))
      return false;
    // 缓存清理属于可重试收尾，磁盘异常不能变成脱离页面的未处理Future。
    try {
      // 目标已被系统回收视为已清理，存在才删除本次独占目录。
      if (await stage.exists()) await stage.delete(recursive: true);
      // 异步删除只释放对应身份，不清空后来可能创建的另一个缓存。
      if (identical(_staging, stage)) _staging = null;
      return true;
    } catch (_) {
      // 失败保留原路径，重试必须先清理它而非失去引用后继续创建目录。
      return false;
    }
  }

  /// 页面结束释放请求和本次缓存，应用强停后的残留只属于系统缓存不作为成功下载。
  @override
  void dispose() {
    _client?.close(force: true);
    unawaited(_clearStage());
    super.dispose();
  }

  /// 状态区明确区分传输完成与另存完成，返回前必须先取消仍在进行的传输。
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_running && !_saving,
    child: Scaffold(
      appBar: AppBar(title: const Text('下载文件')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SelectableText(widget.url), const SizedBox(height: 12),
          Text(_name),
          Text(_status),
          // 仅清单同步异常时补充提示，不把文件成功状态改成失败。
          if (_historyError != null) Text(_historyError!),
          Text(
            '已下载 $_received 字节${_length < 0 ? ' · 总大小未知' : ' / $_length 字节'}',
          ),
          const Text(
            '按当前站点登录信息发起HTTP(S)下载。重试从头开始；下载完成后仍需选择保存位置。不会自动打开、安装文件；离开本页将清理临时下载。',
          ),
          // 已知长度显示比例，未知长度不伪造百分比。
          if (_running || _saving)
            LinearProgressIndicator(
              value: _saving || _length <= 0
                  ? null
                  : (_received / _length).clamp(0, 1),
            ),
          FilledButton(
            onPressed: _running || _saving ? null : _start,
            child: Text(_received == 0 ? '确认并开始下载' : '从头重新下载'),
          ),
          // 仅传输中开放取消，保存器已开始写外部文件时不伪造可取消能力。
          if (_running)
            OutlinedButton(onPressed: _cancel, child: const Text('取消下载')),
          // 完整缓存才显示另存入口，失败或未开始的请求没有可保存文件。
          if (_done)
            FilledButton.icon(
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.save_alt),
              label: const Text('选择位置并保存文件'),
            ),
        ],
      ),
    ),
  );
}
