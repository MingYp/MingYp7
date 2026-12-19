// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_page_tools_domain.dart
// 职责：网页取色与视频地址嗅探的纯规则和注入脚本：CSS 颜色转十六进制、视频地址清洗、取色元素数据模型。
// 对外入口：BrowserPickedColor、browserCssColorToHex、parseBrowserVideoSniffResult、
//           buildBrowserVideoSniffScript、buildBrowserColorPickScript。
// 取舍：脚本只读取当前页面 DOM 与已加载资源地址，不发起网络探测、不读取 Cookie/登录态；
//       取色只读取计算后的背景/文字/边框颜色，不修改网页元素；视频列表最多 50 条并去重。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 取色数据模型
/// 用户点选网页元素后取回的颜色信息：标签、背景色、文字色、边框色与文字摘要。
class BrowserPickedColor {
  /// 构造：颜色字段保留 CSS 原值（rgb/rgba/hex/transparent），由界面再转十六进制展示。
  const BrowserPickedColor({
    required this.tag,
    required this.background,
    required this.textColor,
    required this.border,
    required this.sample,
  });

  /// 元素标签名（小写，例如 div、button）。
  final String tag;

  /// 元素计算后的背景色 CSS 文本。
  final String background;

  /// 元素计算后的文字颜色 CSS 文本。
  final String textColor;

  /// 元素计算后的上边框颜色 CSS 文本。
  final String border;

  /// 元素文本摘要（最多 60 个 UTF-16 码元），用于确认取到的是哪一块。
  final String sample;

  /// 从 JS 回传的 JSON 映射还原；字段缺失或类型不对时用空串兜底。
  factory BrowserPickedColor.fromJson(Map<String, Object?> json) {
    /// 读取一个字符串字段：非字符串或缺失都返回空串，避免坏数据崩溃。
    String text(String key) => json[key] is String ? json[key] as String : '';
    return BrowserPickedColor(
      tag: text('tag'),
      background: text('bg'),
      textColor: text('color'),
      border: text('border'),
      sample: text('text'),
    );
  }

  /// 背景色十六进制文本（无法换算时回退原始 CSS 文本）。
  String get backgroundHex => browserCssColorToHex(background);

  /// 文字颜色十六进制文本（无法换算时回退原始 CSS 文本）。
  String get textHex => browserCssColorToHex(textColor);

  /// 边框颜色十六进制文本（无法换算时回退原始 CSS 文本）。
  String get borderHex => browserCssColorToHex(border);
}
// #endregion

// #region CSS 颜色换算
/// 把浏览器计算后的 rgb()/rgba() 颜色文本转为 #RRGGBB 或 #RRGGBBAA。
///
/// 已是 #hex 的文本转大写；命名色（如 transparent）原样返回，让用户仍能看到有效原值。
String browserCssColorToHex(String css) {
  final String text = css.trim();
  // 空值没有颜色可显示，返回空串由界面提示「未设置」。
  if (text.isEmpty) return '';
  // 已是十六进制颜色时统一大写显示，不强行补全缩写形式。
  if (text.startsWith('#')) return text.toUpperCase();
  final RegExpMatch? match = RegExp(
    r'^rgba?\(\s*([\d.]+)\s*[,\s]\s*([\d.]+)\s*[,\s]\s*([\d.]+)\s*(?:[,\s/]\s*([\d.]+))?\s*\)$',
    caseSensitive: false,
  ).firstMatch(text);
  // 不是 rgb/rgba 形式（如 transparent、color(srgb ...)）保留原文展示。
  if (match == null) return text;
  int channel(int index) {
    final double? value = double.tryParse(match.group(index) ?? '');
    // 解析失败时按 0 处理；合法值夹到 0..255 并四舍五入为整数。
    if (value == null || !value.isFinite) return 0;
    return value.round().clamp(0, 255);
  }

  final String hex = '#'
      '${channel(1).toRadixString(16).padLeft(2, '0')}'
      '${channel(2).toRadixString(16).padLeft(2, '0')}'
      '${channel(3).toRadixString(16).padLeft(2, '0')}';
  // rgba 的 alpha 小于 1 时才附加透明度两位十六进制，不透明的颜色保持简短。
  final double? alpha = double.tryParse(match.group(4) ?? '');
  if (alpha != null && alpha.isFinite && alpha < 1) {
    final int a = (alpha.clamp(0.0, 1.0) * 255).round();
    return ('$hex${a.toRadixString(16).padLeft(2, '0')}').toUpperCase();
  }
  return hex.toUpperCase();
}
// #endregion

// #region 视频地址嗅探脚本与解析
/// 生成视频地址嗅探脚本：从当前页面 DOM 与已加载资源中收集 http(s) 视频地址并去重。
///
/// 不发起任何请求、不探测 m3u8 分片；只返回 JSON 字符串数组，最多 50 条。
String buildBrowserVideoSniffScript() {
  return <String>[
    '(function(){',
    '  var out=[];',
    '  function add(u){',
    '    if(!u)return;',
    '    try{',
    '      var abs=new URL(String(u),location.href).href;',
    '      if(!/^https?:/i.test(abs))return;',
    '      if(out.indexOf(abs)<0)out.push(abs);',
    '    }catch(e){}',
    '  }',
    '  var videos=document.querySelectorAll("video");',
    '  for(var i=0;i<videos.length;i++){',
    '    var v=videos[i];',
    '    add(v.currentSrc);add(v.src);',
    '    var sources=v.querySelectorAll("source");',
    '    for(var j=0;j<sources.length;j++){add(sources[j].src||sources[j].getAttribute("src"));}',
    '  }',
    '  var allSources=document.querySelectorAll("source[src]");',
    '  for(var k=0;k<allSources.length;k++){',
    '    var s=allSources[k];',
    '    var t=String(s.type||"");',
    '    var parent=s.closest&&s.closest("video,audio");',
    '    if(parent||/video|mpegurl|mp4|webm|flv|mov|mkv/i.test(t)){add(s.src||s.getAttribute("src"));}',
    '  }',
    '  try{',
    '    var entries=performance.getEntriesByType("resource");',
    '    for(var n=0;n<entries.length;n++){',
    '      var name=String(entries[n].name||"");',
    '      if(/\\.(mp4|m3u8|webm|flv|mov|mkv)(\\?|#|\$)/i.test(name))add(name);',
    '    }',
    '  }catch(e){}',
    '  return JSON.stringify(out.slice(0,50));',
    '})()',
  ].join('\n');
}

/// 解析视频嗅探脚本返回的 JSON 字符串数组；非法、非 http(s)、重复项一律过滤。
List<String> parseBrowserVideoSniffResult(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    // 非 JSON 文本（站点拦截了脚本或返回其他内容）当作没有找到视频。
    return const <String>[];
  }
  // 只有数组结果才可解析，映射或字符串都按空结果处理。
  if (decoded is! List) return const <String>[];
  final List<String> result = <String>[];
  // 逐条保留合法的 http(s) 地址并去重，最多 50 条与脚本上限一致。
  for (final Object? item in decoded) {
    // 非字符串地址不可用，直接跳过。
    if (item is! String) continue;
    final String url = item.trim();
    // 只接受 http/https 地址，避免把 javascript:/file: 当成可下载资源。
    if (!url.startsWith('http://') && !url.startsWith('https://')) continue;
    // 重复地址不重复列出，结果最多 50 条。
    if (!result.contains(url) && result.length < 50) result.add(url);
  }
  return result;
}
// #endregion

// #region 取色脚本
/// 生成元素取色脚本：下一次长按（约 0.55 秒）页面元素时读取计算后颜色并发到 MingYpColor 通道。
///
/// 只绑定一次全局指针/长按监听；每次调用只把 __mingypColorPickActive 重新置真，
/// 触发取色时阻止随后的点击跳转并恢复鼠标样式，不会持续修改网页。
String buildBrowserColorPickScript() {
  return <String>[
    '(function(){',
    '  if(!window.__mingypColorPickBound){',
    '    window.__mingypColorPickBound=true;',
    '    var timer=null,startX=0,startY=0;',
    '    function cancel(){if(timer){clearTimeout(timer);timer=null;}}',
    '    document.addEventListener("pointerdown",function(ev){',
    '      if(!window.__mingypColorPickActive)return;',
    '      cancel();startX=ev.clientX||0;startY=ev.clientY||0;',
    '      timer=setTimeout(function(){pick(ev);},550);',
    '    },true);',
    '    document.addEventListener("pointermove",function(ev){',
    '      if(!window.__mingypColorPickActive||!timer)return;',
    '      if(Math.abs((ev.clientX||0)-startX)>12||Math.abs((ev.clientY||0)-startY)>12)cancel();',
    '    },true);',
    '    document.addEventListener("pointerup",cancel,true);',
    '    document.addEventListener("pointercancel",cancel,true);',
    '    document.addEventListener("contextmenu",function(ev){',
    '      if(!window.__mingypColorPickActive)return;',
    '      ev.preventDefault();ev.stopPropagation();pick(ev);',
    '    },true);',
    '    document.addEventListener("click",function(ev){',
    '      if(window.__mingypSuppressClick){ev.preventDefault();ev.stopPropagation();}',
    '    },true);',
    '    function pick(ev){',
    '      if(!window.__mingypColorPickActive)return;',
    '      window.__mingypColorPickActive=false;cancel();',
    '      window.__mingypSuppressClick=true;',
    '      setTimeout(function(){window.__mingypSuppressClick=false;},800);',
    '      try{ev.preventDefault();ev.stopPropagation();}catch(e){}',
    '      var el=ev.target;',
    '      if(!el||!el.nodeType||el.nodeType!==1)el=document.body;',
    '      if(!el)return;',
    '      try{document.documentElement.style.cursor="";}catch(e){}',
    '      var s=window.getComputedStyle(el);',
    '      var info={tag:String(el.tagName||"").toLowerCase(),',
    '        bg:s.backgroundColor||"",color:s.color||"",',
    '        border:s.borderTopColor||"",',
    '        text:String(el.innerText||"").replace(/\\s+/g," ").slice(0,60)};',
    '      if(window.MingYpColor){window.MingYpColor.postMessage(JSON.stringify(info));}',
    '    }',
    '  }',
    '  window.__mingypColorPickActive=true;',
    '  try{document.documentElement.style.cursor="crosshair";}catch(e){}',
    '})()',
  ].join('\n');
}

/// 取消取色模式（如用户打开菜单但没点元素）：清掉标志并恢复鼠标指针样式。
String buildBrowserCancelColorPickScript() {
  return <String>[
    '(function(){window.__mingypColorPickActive=false;',
    'try{document.documentElement.style.cursor="";}catch(e){}})()',
  ].join('\n');
}
// #endregion
