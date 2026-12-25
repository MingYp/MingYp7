// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_tools_domain.dart
// 职责：浏览器增强工具的纯设置模型、自定义搜索引擎规则与页面脚本生成，不依赖界面或数据库。
// 对外入口：CustomSearchEngine、BrowserToolSettings、parseCustomSearchEngine、buildCustomSearchUri、
//           buildBrowserToolsScript、browserToolsScript。
// 取舍：脚本在网页自己的 DOM 上做「显示层」修改（隐藏图片、缩放、暗色滤镜、视频倍速），
//       不拦截或改写网络请求；所有设置缺省为关闭/原样，旧偏好缺失时保持原行为。
// ─────────────────────────────────────────────────────────────

import 'dart:convert';

// #region 自定义搜索引擎
/// 用户自定义的一条搜索引擎：显示名称与含 %s 占位符的查询地址模板。
class CustomSearchEngine {
  /// 构造：名称与模板由 [parseCustomSearchEngine] 校验后传入，避免保存无效规则。
  const CustomSearchEngine({required this.name, required this.template});

  /// 搜索引擎显示名称，例如「知乎」。
  final String name;

  /// 查询地址模板，例如 `https://www.zhihu.com/search?type=content&q=%s`。
  final String template;

  /// 编码为 JSON 对象，供浏览器设置表保存。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'template': template,
  };

  /// 从保存的 JSON 还原；字段类型或模板不合法时返回 null，由调用方跳过该条。
  static CustomSearchEngine? fromJson(Object? raw) {
    // 只有 JSON 对象才可能包含名称与模板字段。
    if (raw is! Map) return null;
    final Object? name = raw['name'];
    final Object? template = raw['template'];
    // 两个字段都必须是字符串，其他类型视为损坏记录。
    if (name is! String || template is! String) return null;
    try {
      // 名称或模板不合法时丢弃这一条，不影响其他设置项
      return parseCustomSearchEngine(name, template);
    } on FormatException {
      // 损坏的自定义引擎不阻止其他设置读取，直接丢弃这一条。
      return null;
    }
  }
}

/// 校验并创建自定义搜索引擎；名称 1～20 字，模板必须是含 `%s` 的 HTTP(S) 地址。
CustomSearchEngine parseCustomSearchEngine(String name, String template) {
  final String cleanName = name.trim();
  final String cleanTemplate = template.trim();
  // 名称为空或过长都不利于在菜单里辨认与显示。
  if (cleanName.isEmpty || cleanName.length > 20) {
    throw const FormatException('搜索引擎名称需为 1 至 20 个字符');
  }
  // 模板必须带至少一个 %s 占位符，否则无法把关键词放进查询地址。
  if (!cleanTemplate.contains('%s')) {
    throw const FormatException(
      '搜索地址模板必须包含 %s 占位符，例如 https://example.com/search?q=%s',
    );
  }
  // 用示例关键词试拼一次，确保模板能组成合法的 HTTP(S) 地址。
  final Uri? probe = Uri.tryParse(cleanTemplate.replaceAll('%s', 'test'));
  // 解析失败、非 HTTP(S) 或缺少主机名都视为无效模板，拒绝保存。
  if (probe == null ||
      !(probe.scheme == 'http' || probe.scheme == 'https') ||
      !probe.hasAuthority ||
      probe.host.isEmpty) {
    throw const FormatException('搜索地址模板必须是有效的 http:// 或 https:// 网址');
  }
  // 模板长度限制在 500 字符内，避免把大段文本写进设置表。
  if (cleanTemplate.length > 500) {
    throw const FormatException('搜索地址模板过长，最多 500 个字符');
  }
  return CustomSearchEngine(name: cleanName, template: cleanTemplate);
}

/// 用自定义引擎拼出可加载的搜索地址；关键词按 URI 组件编码，模板无效时返回 null。
Uri? buildCustomSearchUri(CustomSearchEngine engine, String query) {
  final String encoded = Uri.encodeComponent(query.trim());
  final Uri? uri = Uri.tryParse(engine.template.replaceAll('%s', encoded));
  // 只有完整 HTTP(S) 地址才交给 WebView，防止模板被改成其它 scheme。
  if (uri == null ||
      !(uri.scheme == 'http' || uri.scheme == 'https') ||
      !uri.hasAuthority) {
    return null;
  }
  return uri;
}
// #endregion

// #region 工具设置模型
/// 内置可选字号档位（百分比）；页面下拉直接使用。
const List<int> kBrowserFontSizes = <int>[80, 90, 100, 110, 125, 150, 175, 200];

/// 内置可选视频倍速；页面下拉直接使用。
const List<double> kBrowserVideoSpeeds = <double>[
  0.5,
  0.75,
  1.0,
  1.25,
  1.5,
  2.0,
];

/// 浏览器增强设置：桌面版、无图、字号、强制暗色、视频倍速、搜索引擎选择与自定义引擎。
class BrowserToolSettings {
  /// 构造：所有字段都有安全缺省值，旧用户首次打开保持原有浏览行为。
  const BrowserToolSettings({
    this.desktopSite = false,
    this.noImages = false,
    this.webglGuard = false,
    this.fontSizePercent = 100,
    this.forceDark = false,
    this.videoSpeed = 1.0,
    this.searchEngineKey = 'bing',
    this.customEngines = const <CustomSearchEngine>[],
  });

  /// 是否请求桌面版网站（设置桌面 User-Agent）。
  final bool desktopSite;

  /// 是否无图模式（隐藏图片、视频与画布）。
  final bool noImages;

  /// 通用画布与动画限耗：压缩 WebGL 画布内部分辨率并限制 rAF 帧率，对所有网站一视同仁。
  final bool webglGuard;

  /// 页面缩放百分比，100 表示原样。
  final int fontSizePercent;

  /// 是否强制暗色（CSS 反色滤镜，图片与视频再反回原色）。
  final bool forceDark;

  /// 视频播放倍速，1.0 表示原速。
  final double videoSpeed;

  /// 当前搜索引擎键：内置引擎名，或 `custom:<名称>` 指向自定义引擎。
  final String searchEngineKey;

  /// 用户自定义搜索引擎列表。
  final List<CustomSearchEngine> customEngines;

  /// 按设置中的键找到当前使用的自定义引擎；不是自定义或已删除时返回 null。
  CustomSearchEngine? get activeCustomEngine {
    // 只有 custom: 前缀的键才对应自定义引擎，其余按键走内置引擎。
    if (!searchEngineKey.startsWith('custom:')) return null;
    final String name = searchEngineKey.substring('custom:'.length);
    // 按名称查找，找不到说明该自定义引擎已被删除，调用方回退内置引擎。
    for (final CustomSearchEngine engine in customEngines) {
      // 名称命中即返回该引擎，供地址栏与划词菜单使用。
      if (engine.name == name) return engine;
    }
    return null;
  }

  /// 序列化为设置表里的 JSON 文本。
  Map<String, Object?> toJson() => <String, Object?>{
    'desktopSite': desktopSite,
    'noImages': noImages,
    'webglGuard': webglGuard,
    'fontSizePercent': fontSizePercent,
    'forceDark': forceDark,
    'videoSpeed': videoSpeed,
    'searchEngineKey': searchEngineKey,
    'customEngines': <Map<String, Object?>>[
      // 逐条序列化自定义引擎，保存名称与带占位符的模板。
      for (final CustomSearchEngine engine in customEngines) engine.toJson(),
    ],
  };

  /// 从设置表读取的 JSON 还原；字段缺失或非法时逐项回退默认值，不抛异常。
  static BrowserToolSettings fromJson(Object? raw) {
    // 不是 JSON 对象时整份回退默认设置，避免页面打不开。
    if (raw is! Map) return const BrowserToolSettings();
    final Object? desktop = raw['desktopSite'];
    final Object? noImages = raw['noImages'];
    final Object? webglGuard = raw['webglGuard'];
    final Object? fontSize = raw['fontSizePercent'];
    final Object? dark = raw['forceDark'];
    final Object? speed = raw['videoSpeed'];
    final Object? engineKey = raw['searchEngineKey'];
    final List<CustomSearchEngine> engines = <CustomSearchEngine>[];
    final Object? rawEngines = raw['customEngines'];
    // 只在列表形式下读取自定义引擎，非列表按空清单处理。
    if (rawEngines is List) {
      // 逐项校验并收集合法自定义引擎，同名后出现的覆盖前的。
      for (final Object? item in rawEngines) {
        final CustomSearchEngine? engine = CustomSearchEngine.fromJson(item);
        // 非法条目被丢弃，不影响其他有效引擎。
        if (engine != null) {
          engines.removeWhere(
            (CustomSearchEngine old) => old.name == engine.name,
          );
          engines.add(engine);
        }
      }
    }
    final int size = fontSize is int && kBrowserFontSizes.contains(fontSize)
        ? fontSize
        : 100;
    final double rate =
        speed is num && speed.isFinite && speed >= 0.25 && speed <= 3
        ? speed.toDouble()
        : 1.0;
    final String key = engineKey is String && engineKey.trim().isNotEmpty
        ? engineKey.trim()
        : 'bing';
    return BrowserToolSettings(
      desktopSite: desktop == true,
      noImages: noImages == true,
      webglGuard: webglGuard == true,
      fontSizePercent: size,
      forceDark: dark == true,
      videoSpeed: rate,
      searchEngineKey: key,
      customEngines: List<CustomSearchEngine>.unmodifiable(engines),
    );
  }

  /// 复制并只替换显式给出的字段，其余设置保持不变。
  BrowserToolSettings copyWith({
    bool? desktopSite,
    bool? noImages,
    bool? webglGuard,
    int? fontSizePercent,
    bool? forceDark,
    double? videoSpeed,
    String? searchEngineKey,
    List<CustomSearchEngine>? customEngines,
  }) => BrowserToolSettings(
    desktopSite: desktopSite ?? this.desktopSite,
    noImages: noImages ?? this.noImages,
    webglGuard: webglGuard ?? this.webglGuard,
    fontSizePercent: fontSizePercent ?? this.fontSizePercent,
    forceDark: forceDark ?? this.forceDark,
    videoSpeed: videoSpeed ?? this.videoSpeed,
    searchEngineKey: searchEngineKey ?? this.searchEngineKey,
    customEngines: customEngines ?? this.customEngines,
  );
}

/// 通用「画布与动画限耗」文档开始脚本：不含任何域名或站点判断，对所有网站与 iframe 一致生效。
/// 作用：1）把画布内部分辨率按比例压到最大边 960px（getter 返回实际存储值，网页读到的宽高比例一致）；
/// 2）把 requestAnimationFrame 限到约 30fps 并在页面不可见时跳过回调，降低软渲染 WebGL 页的 CPU/显存峰值。
const String kBrowserWebglGuardScript = r'''
(function () {
  // 同一窗口幂等保护：避免单页应用或重复注入时套娃包装导致尺寸被反复缩放。
  if (window.__mingypWebglGuard) return;
  window.__mingypWebglGuard = true;
  // 画布内部分辨率最大边像素上限；超出时宽高按比例一起缩小，不拉伸画面。
  var MAX_SIDE = 960;
  try {
    // 取出原生 width/height 属性描述符，通过原生 setter/getter 读写，保证网页读回的是真实尺寸。
    var wDesc = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, 'width');
    var hDesc = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, 'height');
    // 记录网页原本想要的逻辑宽高，配合双向 setter 联动时保持原始比例。
    var sizes = new WeakMap();
    // 防止 applyDims 内部同时写宽高触发彼此 setter 造成递归调用。
    var applying = false;
    function applyDims(cv, w, h) {
      // 正在内部写入时忽略外部嵌套触发，直接结束避免死循环。
      if (applying) return;
      applying = true;
      try {
        // 长边超过 MAX_SIDE 才按比例缩放，原本较小的画布不放大。
        var scale = Math.min(1, MAX_SIDE / Math.max(w, h));
        wDesc.set.call(cv, Math.max(1, Math.round(w * scale)));
        hDesc.set.call(cv, Math.max(1, Math.round(h * scale)));
        sizes.set(cv, { w: w, h: h });
      } finally {
        // 异常时也要释放重入标记，避免后续画布尺寸永久失效。
        applying = false;
      }
    }
    // 重写画布 width setter：网页单独改宽时，取已知高度按比例同步调整内部像素。
    Object.defineProperty(HTMLCanvasElement.prototype, 'width', {
      configurable: true,
      get: wDesc.get,
      set: function (v) {
        var h = sizes.has(this) ? sizes.get(this).h : hDesc.get.call(this);
        applyDims(this, Number(v) || 1, Number(h) || 1);
      }
    });
    // 重写画布 height setter：网页单独改高时，取已知宽度按比例同步调整内部像素。
    Object.defineProperty(HTMLCanvasElement.prototype, 'height', {
      configurable: true,
      get: hDesc.get,
      set: function (v) {
        var w = sizes.has(this) ? sizes.get(this).w : wDesc.get.call(this);
        applyDims(this, Number(w) || 1, Number(v) || 1);
      }
    });
  } catch (e) {}
  try {
    // 缓存原生 requestAnimationFrame，用于内部排队且不改变网页传入的时间戳参数语义。
    var origRaf = window.requestAnimationFrame.bind(window);
    var lastFire = 0;
    window.requestAnimationFrame = function (cb) {
      function tick(ts) {
        // 页面处于隐藏态时不执行业务回调，只排队等下一帧（不触发后台重绘计算）。
        if (document.hidden) {
          origRaf(tick);
        // 距上次执行满约 33ms（≈30fps）才真正调用网页回调。
        } else if (ts - lastFire >= 33) {
          lastFire = ts;
          cb(ts);
        } else {
          // 距离上次执行不到 33ms 则继续排下一帧，不调用网页回调以省 GPU 帧预算。
          origRaf(tick);
        }
      }
      return origRaf(tick);
    };
  } catch (e) {}
})();
''';
// #endregion

// #region 页面注入脚本
/// 桌面版 User-Agent：使用常见 Android Chrome 桌面版标识，站点据此返回桌面布局。
///
/// 只影响设置之后的新请求；WebView 不能可靠地只改 UA 重载当前页，故切换后由页面重新加载。
const String kDesktopUserAgent =
    'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36';

/// 生成在页面加载完成后注入的增强脚本；不满足条件的开关不产生任何样式。
///
/// 脚本可重复执行：自带 `#mingyp-...` 样式元素或标志位，多次注入不会叠加多个节点。
String buildBrowserToolsScript(BrowserToolSettings settings) {
  final String percent = jsonEncode(settings.fontSizePercent);
  final String speed = jsonEncode(settings.videoSpeed);
  final String darkCss = jsonEncode(
    'html{filter:invert(1) hue-rotate(180deg) !important;background:#ffffff !important;}'
    'img,video,picture,canvas,svg,iframe{filter:invert(1) hue-rotate(180deg) !important;}',
  );
  final String noImageCss = jsonEncode(
    'img,picture,svg,video,canvas{display:none !important;}',
  );
  final StringBuffer js = StringBuffer()
    ..writeln('(function(){')
    ..writeln('try{')
    ..writeln('var noImages=${settings.noImages ? 'true' : 'false'};')
    ..writeln('var forceDark=${settings.forceDark ? 'true' : 'false'};')
    ..writeln('var zoomPercent=$percent;')
    ..writeln('var speed=$speed;')
    ..writeln(
      'function setStyle(id, css){var el=document.getElementById(id);if(!el){el=document.createElement("style");el.id=id;(document.head||document.documentElement).appendChild(el);}el.textContent=css;}',
    )
    ..writeln(
      'function removeStyle(id){var el=document.getElementById(id);if(el&&el.parentNode)el.parentNode.removeChild(el);}',
    )
    ..writeln(
      'if(noImages){setStyle("mingyp-no-image",$noImageCss);}else{removeStyle("mingyp-no-image");}',
    )
    ..writeln(
      'if(forceDark){setStyle("mingyp-force-dark",$darkCss);}else{removeStyle("mingyp-force-dark");}',
    )
    ..writeln(
      'document.documentElement.style.zoom=(zoomPercent===100)?"":(zoomPercent+"%");',
    )
    ..writeln('window.__mingypSpeedValue=speed;')
    ..writeln(
      'document.querySelectorAll("video").forEach(function(v){try{v.playbackRate=speed;}catch(e){}});',
    )
    ..writeln(
      'if(!window.__mingypSpeedBound){window.__mingypSpeedBound=true;document.addEventListener("play",function(ev){var t=ev.target;if(t&&t.tagName==="VIDEO"){try{t.playbackRate=window.__mingypSpeedValue||1;}catch(e){}}},true);}',
    )
    ..writeln(
      'if(!window.__mingypSelectBound){window.__mingypSelectBound=true;var selTimer=null;document.addEventListener("selectionchange",function(){clearTimeout(selTimer);selTimer=setTimeout(function(){var text="";try{text=String(window.getSelection?window.getSelection():"")||"";}catch(e){}text=text.trim();if(!text||text.length>5000)return;if(window.__mingypLastSelection===text)return;window.__mingypLastSelection=text;if(window.MingYpSelection){window.MingYpSelection.postMessage(text);}},700);});}',
    )
    ..writeln('}catch(e){}')
    ..writeln('})();');
  return js.toString();
}
// #endregion
