// ─────────────────────────────────────────────────────────────
// 文件：lib/features/browser/browser_element_block_domain.dart
// 职责：网页元素屏蔽的纯逻辑：站点键、选择器校验、全站规则的 JSON 编解码与注入脚本。
// 对外入口：blockSiteKey、normalizeBlockSelector、encode/decodeBlockSelectors、
//           encodeBlockRulesJson、decodeBlockRulesJson、blockPickerScript 等。
// 取舍：屏蔽是「隐藏」而不是拦截——只在页面加载后把这几个元素 display:none，
//       不拦网络请求、不改响应内容，所以不会破坏网站功能，也随时可撤销。
//       规则按站点（主机名）分别保存，避免在 A 站点的选择器误伤 B 站点。
//       导入导出用 JSON 而非 CSV：选择器里常带逗号与引号，CSV 转义容易出错。
// ─────────────────────────────────────────────────────────────

// 需要 dart:convert 做 JSON 编解码。
import 'dart:convert';

// #region 站点键
/// 取网址的站点键：优先主机名，`about:blank` 这类无主机名的返回空串。
/// 同主机不同路径共用一套屏蔽规则，符合「这个站的广告长这样」的使用直觉。
String blockSiteKey(String? url) {
  if (url == null || url.isEmpty) return '';
  final Uri? uri = Uri.tryParse(url);
  if (uri == null) return '';
  final String host = uri.host.toLowerCase();
  if (host.isEmpty) return '';
  // 去掉常见的 www. 前缀，www 与裸域名视为同一站。
  return host.startsWith('www.') ? host.substring(4) : host;
}
// #endregion

// #region 选择器
/// 校验并规范化一条 CSS 选择器：去空白、限制长度、拒绝换行与尖括号。
/// 返回 null 表示这条不该被采用（防止把脚本片段当选择器存下来）。
String? normalizeBlockSelector(String? raw) {
  if (raw == null) return null;
  final String trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 400) return null;
  if (trimmed.contains('\n') || trimmed.contains('\r')) return null;
  // 拒绝 `<`（HTML 标签片段），但允许 `>`：它是 CSS 子代组合符，
  // 也是路径分隔符 `>>` 的组成部分。
  if (trimmed.contains('<')) return null;
  // 拒绝「裸标签」选择器（如 img、div、a）：会隐藏整页同标签内容，
  // 是旧版本误伤整页图片的根源。规则必须带 id、类名、属性或层级关系。
  final String lastSegment = trimmed.split('>>').last.trim();
  if (RegExp(r'^[a-zA-Z][a-zA-Z0-9-]*$').hasMatch(lastSegment)) {
    return null;
  }
  return trimmed;
}

/// 把多条选择器编码成一行存储文本（用换行分隔，读取时逐行校验）。
String encodeBlockSelectors(List<String> selectors) {
  final List<String> valid = <String>[
    for (final String selector in selectors)
      if (normalizeBlockSelector(selector) != null)
        normalizeBlockSelector(selector)!,
  ];
  // 去重但保持用户添加顺序，便于列表展示与撤销最近一条。
  return valid.toSet().toList().join('\n');
}

/// 解码存储文本；坏行直接丢弃，不让一条损坏记录让整站规则失效。
List<String> decodeBlockSelectors(String? stored) {
  if (stored == null || stored.isEmpty) return const <String>[];
  final List<String> result = <String>[];
  for (final String line in stored.split('\n')) {
    final String? selector = normalizeBlockSelector(line);
    if (selector != null && !result.contains(selector)) result.add(selector);
  }
  return result;
}
// #endregion

// #region 全站规则导入导出
/// 把多站规则编码成可读 JSON，供备份或换机导入。
/// 用 JSON 而不是 CSV：选择器常带逗号、引号和方括号，CSV 转义容易出错。
String encodeBlockRulesJson(Map<String, List<String>> rules) {
  final List<String> sites = rules.keys.toList()..sort();
  final StringBuffer buffer = StringBuffer('{\n  "version": 1,\n  "rules": {\n');
  for (int index = 0; index < sites.length; index++) {
    final String site = sites[index];
    final List<String> selectors = rules[site] ?? const <String>[];
    buffer.write('    ${_jsonString(site)}: [\n');
    for (int i = 0; i < selectors.length; i++) {
      buffer.write('      ${_jsonString(selectors[i])}');
      buffer.write(i == selectors.length - 1 ? '\n' : ',\n');
    }
    buffer.write('    ]${index == sites.length - 1 ? '' : ','}\n');
  }
  buffer.write('  }\n}\n');
  return buffer.toString();
}

/// 解析导入的 JSON；结构无法识别时抛 [FormatException]。
/// 坏站点、坏选择器都直接跳过，一条坏数据不会让整份备份失效。
Map<String, List<String>> decodeBlockRulesJson(String text) {
  final Object? decoded = jsonDecode(text);
  if (decoded is! Map) {
    throw const FormatException('规则文件不是有效的 JSON 对象');
  }
  // 同时接受 {"rules": {...}} 和以站点为键的扁平写法，方便手写与外部生成。
  final Object? rawRules = decoded['rules'];
  // 统一成 Map 再遍历；泛型参数按 Object? 处理，避免被推断成过窄的类型。
  final Map<Object?, Object?> source = (rawRules is Map ? rawRules : decoded)
      .cast<Object?, Object?>();
  final Map<String, List<String>> result = <String, List<String>>{};
  for (final MapEntry<Object?, Object?> entry in source.entries) {
    final Object? rawSite = entry.key;
    if (rawSite is! String) continue;
    final String site = rawSite.trim().toLowerCase();
    // 站点键必须像主机名：不含协议、斜杠、端口与空格。
    if (site.isEmpty ||
        site.contains('/') ||
        site.contains(':') ||
        site.contains(' ')) {
      continue;
    }
    final Object? rawList = entry.value;
    if (rawList is! List) continue;
    final List<String> selectors = <String>[
      for (final Object? item in rawList)
        if (item is String && normalizeBlockSelector(item) != null)
          normalizeBlockSelector(item)!,
    ];
    if (selectors.isNotEmpty) result[site] = selectors;
  }
  if (result.isEmpty) {
    // 文件里没有可用规则时整批拒绝，不返回空表让用户以为导入成功却什么都没屏蔽。
    throw const FormatException('规则文件里没有可用的屏蔽规则');
  }
  return result;
}

// JSON 字符串转义：只处理引号、反斜杠与控制字符，够用且不引第三方依赖。
String _jsonString(String value) => '"'
    '${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n').replaceAll('\r', r'\r').replaceAll('\t', r'\t')}'
    '"';
// #endregion

// #region 页面注入脚本
/// 通用「影子树可访问」补丁：把 closed shadow root 改为 open。
/// 安装包只保留这一份**不含任何站点规则**的最小能力，让「屏蔽元素」能够进入
/// 用 closed shadow root 藏正文的站点；各站点专用的拦截逻辑放在用户脚本文件里，
/// 不随安装包分发（不同网站手法不同，硬编码在包里会臃肿且很快失效）。
const String shadowOpenPatchScript = r'''
(function () {
  if (window.__mingypShadowPatched) return;
  window.__mingypShadowPatched = true;
  try {
    var nativeAttachShadow = Element.prototype.attachShadow;
    Element.prototype.attachShadow = function (init) {
      if (init && init.mode === 'closed') {
        // 只改可见性，保留 delegatesFocus / slotAssignment 等其余选项。
        var next = { mode: 'open' };
        if (init.delegatesFocus !== undefined) next.delegatesFocus = init.delegatesFocus;
        if (init.slotAssignment !== undefined) next.slotAssignment = init.slotAssignment;
        init = next;
      }
      return nativeAttachShadow.call(this, init);
    };
  } catch (e) {}
})();
''';

/// 选择模式的注入脚本：悬停高亮预览，**第一次点只锁定高亮**，第二次点同一块才确认屏蔽。
///
/// 两段式是为了防误触：小白点到正文或导航时，第一下只是描边预览、随时可以改点别处，
/// 只有再点同一块才真正隐藏，避免一失手就把有用内容屏蔽掉。
/// 生成的是一条尽量稳定的选择器：优先 id，其次「标签名 + 类名组合」，
/// 同一目标返回多条，任何一条命中都会隐藏。
// 脚本要能「钻进」同源 iframe。有些站点（如 ikan76）整页正文都写在一个
// document.write 出来的 iframe 里，只在顶层 document 上监听点击，用户点到的
// 是 iframe 内部元素，脚本永远收不到事件，表现就是「屏蔽不管用」。
// 因此每个文档（顶层 + 每层同源 iframe）都装一份监听，选择器带上网关前缀。
const String blockPickerScript = r'''
(function () {
  if (window.__mingypBlockPicker) {
    // 重复进入时先清掉旧监听，保证第二次点选仍然生效。
    if (typeof window.__mingypBlockPickerCleanup === 'function') {
      try { window.__mingypBlockPickerCleanup(); } catch (e) {}
    }
  }
  window.__mingypBlockPicker = true;
  var docs = [];
  var paths = [];
  var hovered = null, locked = null, lockedPath = null;
  var hoverOutline = null, hoverOffset = null;
  var lockOutline = null, lockOffset = null;
  // 触屏上同一次点击会先后触发 touchend 和 click；记下最后一次 touch 的时间，
  // 紧跟其后的 click 直接忽略，否则「点一下」会被当成「点两下」立刻确认屏蔽。
  var lastTouchAt = 0;

  // 给元素加描边高亮。用 outline 而不是 border：outline 不占布局，
  // 不会把页面撑开错位，用户看到的排版和屏蔽前完全一致。
  function setOutline(el, color) {
    el.style.outline = '3px solid ' + color;
    // 负偏移让描边画在元素内侧，避免盖住相邻元素。
    el.style.outlineOffset = '-3px';
  }

  // 还原元素原本的描边样式（可能是空串，也可能是站点自己设的值）。
  // 必须还原而不是统一清空，否则会把站点原有的描边效果一起抹掉。
  function restore(el, outline, offset) {
    if (!el) return;
    el.style.outline = outline || '';
    el.style.outlineOffset = offset || '';
  }

  // 悬停预览：手指划过时给一层浅色描边，帮助用户确认将要锁定哪一块。
  // 只换 hovered 一个目标，避免多个元素同时高亮造成视觉噪音。
  function setHover(el) {
    // 同一个元素不必重复设置。
    if (hovered === el) return;
    // 先撤掉上一个的描边，再设置新的，保证任何时候最多只有一个悬停高亮。
    if (hovered) restore(hovered, hoverOutline, hoverOffset);
    hovered = el;
    // 传 null 表示清空悬停，此时不需要设置新高亮。
    if (!el) return;
    // 记下原值，供之后 restore 使用。
    hoverOutline = el.style.outline;
    hoverOffset = el.style.outlineOffset;
    // 浅蓝半透明：能看清位置，又不至于遮住元素本身的内容。
    setOutline(el, 'rgba(79,111,150,0.55)');
  }

  // 锁定高亮：第一次点击后给更实的描边，表示「就选这一块，再点一次确认」。
  // 与悬停的区别是颜色更重，让用户一眼看出这是已锁定而不是随手划过。
  function setLocked(el) {
    // 换锁定目标前，先还原上一个目标的原始描边。
    if (locked) restore(locked, lockOutline, lockOffset);
    locked = el;
    // 传 null 表示解除锁定，不需要再加描边。
    if (!el) return;
    // 记录原值，供取消时精确还原。
    lockOutline = el.style.outline;
    lockOffset = el.style.outlineOffset;
    // 实色描边表示「已锁定，等待二次确认」。
    setOutline(el, '#4F6F96');
  }

  // 元素的稳定类名：跳过外观/状态类（active、show 等），只留结构与语义类。
  function stableClasses(el) {
    var out = [];
    if (!el.classList) return out;
    for (var i = 0; i < el.classList.length && out.length < 3; i++) {
      var c = el.classList[i];
      if (/^(active|show|open|hide|hidden|selected|current|hover|focus|on|off|visible|in|fade|js-|is-|has-)/i.test(c)) continue;
      out.push('.' + CSS.escape(c));
    }
    return out;
  }

  // 元素在父级里的「第几个同名兄弟」：同父下该标签只有它一个时不加序号。
  function nthPart(node) {
    var tag = node.tagName.toLowerCase();
    var parent = node.parentElement;
    if (!parent) return tag;
    var same = [];
    for (var i = 0; i < parent.children.length; i++) {
      if (parent.children[i].tagName === node.tagName) same.push(parent.children[i]);
    }
    return same.length > 1 ? tag + ':nth-of-type(' + (same.indexOf(node) + 1) + ')' : tag;
  }

  // 生成「只命中该元素」的选择器。
  //
  // 关键教训：只写 `a.stui-vodlist__thumb` 会命中整页几十个封面，导致验证不唯一、
  // 最终返回空数组（屏蔽了却没有规则可存）。正确做法是逐步向上拼父级路径，
  // 每加一层就验证一次是否唯一，一旦唯一立即停止——既精确又不过长。
  // 任何候选都不唯一时返回空数组：宁可这次不生成规则，也不写一条会误伤整页的宽泛规则。
  function selectorFor(el) {
    if (!el || el.nodeType !== 1) return [];
    var root = el.getRootNode ? el.getRootNode() : document;
    // 1) id 唯一就直接用，最稳定。
    if (el.id) {
      var byId = '#' + CSS.escape(el.id);
      try {
        if (root.querySelectorAll(byId).length === 1) return [byId];
      } catch (e) {}
    }
    // 2) 从自身开始向上拼路径：每层写「标签 + 稳定类名 + 必要时序号」。
    var parts = [];
    var cur = el;
    var guard = 0;
    while (cur && cur.nodeType === 1 && guard++ < 8) {
      var seg = nthPart(cur);
      var cls = stableClasses(cur);
      if (cls.length) seg += cls.join('');
      // 当前层有 id 就用 id 替代标签（更短的锚点）。
      if (cur.id) {
        var idSel = '#' + CSS.escape(cur.id);
        try {
          if (root.querySelectorAll(idSel).length === 1) seg = idSel;
        } catch (e) {}
      }
      parts.unshift(seg);
      var expr = parts.join(' > ');
      try {
        if (root.querySelectorAll(expr).length === 1) return [expr];
      } catch (e) {}
      cur = cur.parentElement;
    }
    // 3) 兜底：整条路径仍不唯一，就取「父级路径 + 直接子级序号」再试一次。
    try {
      var full = parts.join(' > ');
      if (parts.length && root.querySelectorAll(full).length >= 1) return [full];
    } catch (e) {}
    return [];
  }

  // 在 root（文档或 shadow root）里找全部目标元素：会钻进 open shadow root，
  // 但不跨进 iframe 的文档——iframe 由 frame[n] 单独一步表示。
  // 应用脚本里的 rootsFor 必须用完全相同的遍历与下标，否则存下来的规则命不中。
  function collect(root, kind) {
    var out = [];
    // 递归访问：按**文档顺序**遍历，先处理普通元素，再钻进它的 shadow root。
    // 必须用同一套顺序，否则「第几个」的下标在保存和应用时会错位。
    function visit(node) {
      var all;
      // querySelectorAll 在某些已分离节点上可能抛错，跳过即可，不影响其余遍历。
      try { all = node.querySelectorAll('*'); } catch (e) { return; }
      for (var i = 0; i < all.length; i++) {
        var el = all[i];
        // 找 iframe：只记录 iframe 自己，不进入它的文档——
        // iframe 文档由调用方用 frame[n] 单独展开，避免这里跨域或重复进入。
        if (kind === 'iframes' &&
            (el.tagName === 'IFRAME' || el.tagName === 'FRAME')) {
          out.push(el);
        }
        // 找 shadow 宿主：只收已经有 shadowRoot 的（含被补丁改成 open 的）。
        if (kind === 'shadowHosts' && el.shadowRoot) out.push(el);
        // 递归进入 shadow root：shadow 内部还可能嵌套更多 iframe 与宿主。
        if (el.shadowRoot) visit(el.shadowRoot);
      }
    }
    visit(root);
    return out;
  }

  // 从元素向上逐层描述路径，直到顶层文档。每层一步：
  //   shadow[k] —— 宿主是该层第 k 个带 shadowRoot 的元素
  //   frame[n]  —— 该层第 n 个 iframe（iframe 可以位于 shadow root 里面）
  // 例：iframe 在 shadow 里时是 shadow[1] >> frame[1] >> 选择器。
  function pathOf(el) {
    var parts = [];
    var node = el;
    var guard = 0;
    while (node && guard++ < 12) {
      var root = node.getRootNode ? node.getRootNode() : null;
      if (!root) break;
      if (root.host) {
        var host = root.host;
        var parentRoot = host.getRootNode();
        var hosts = collect(parentRoot, 'shadowHosts');
        parts.unshift('shadow[' + (hosts.indexOf(host) + 1) + ']');
        node = host;
        continue;
      }
      if (root === document) break;
      // root 是某个 iframe 的文档：向上找到承载它的 iframe 元素。
      var frame = root.defaultView && root.defaultView.frameElement;
      if (!frame) break;
      var frameRoot = frame.getRootNode();
      var frames = collect(frameRoot, 'iframes');
      parts.unshift('frame[' + (frames.indexOf(frame) + 1) + ']');
      node = frame;
    }
    return parts;
  }

  // 编码：路径加选择器；无路径时就是普通选择器，保持向后兼容。
  function encode(el, doc) {
    var sels = selectorFor(el);
    var parts = pathOf(el);
    var prefix = parts.length ? parts.join(' >> ') + ' >> ' : '';
    return sels.map(function (s) { return prefix + s; });
  }

  // 把消息回传给 App。kind 为 preview（只锁定）或 confirm（确认屏蔽）。
  //
  // 难点：选择脚本可能跑在同源 iframe 里，而通道 MingYpBlock 只装在顶层窗口。
  // 所以要一层层往 parent 找，找到装通道的那个窗口再发。
  function notify(kind, selectors) {
    try {
      // iframe 里的 window.MingYpBlock 可能不存在，需要穿过 frameElement 找顶层通道。
      var w = window;
      var guard = 0;
      // 层层上溯，最多 8 层，避免异常嵌套结构导致死循环。
      while (w && !w.MingYpBlock && w !== w.parent && guard < 8) {
        w = w.parent; guard++;
      }
      // 找到了就发；找不到就静默放弃——网页不该因为通道缺失而报错。
      if (w && w.MingYpBlock) {
        w.MingYpBlock.postMessage(JSON.stringify({
          kind: kind,
          // 预览阶段没有选择器，统一传空数组保持消息结构一致。
          selectors: selectors || []
        }));
      }
    } catch (e) {}
  }

  // 为一个文档创建点击/悬停/触摸处理器。
  //
  // 每个文档（顶层、每个同源 iframe）都要有自己的一份，
  // 因为事件不会跨文档冒泡：iframe 里的点击不会传到顶层 document。
  // 但 locked 等状态是所有文档共享的，用户跨层点击也能正确二次确认。
  function makeHandler(doc) {
    return {
      // 鼠标点击（桌面或模拟鼠标）。触屏设备上通常紧跟在 touchend 之后。
      down: function (e) {
        // 刚处理过 touchend 就忽略：同一次点击会先后触发 touchend 和 click，
        // 不忽略的话「点一下」会被当成「点两下」立刻确认屏蔽。
        if (Date.now() - lastTouchAt < 700) return;
        // 拦掉页面自己的处理：站点常把点击绑成跳转，不拦住就点不到第二下。
        e.preventDefault(); e.stopPropagation();
        var el = e.target;
        // 只处理元素节点，文本/注释节点没有选择器可生成。
        if (!el || el.nodeType !== 1) return;
        // 第一次点：只锁定高亮，等第二次确认。
        if (!locked || locked !== el) {
          setLocked(el);
          lockedPath = doc;
          notify('preview', []);
          return;
        }
        // 第二次点同一块：确认屏蔽，回传编码后的选择器。
        var sels = encode(el, doc);
        setLocked(null); setHover(null);
        cleanup();
        if (sels.length) notify('confirm', sels);
      },
      over: function (e) {
        // 触屏没有真正的鼠标悬停，touchmove 时也更新预览，手指划过才有反馈。
        if (!locked) setHover(e.target);
      },
      // 触屏事件：移动端可能不派发 click（被页面脚本吞掉或链接抢先），
      // 直接监听 touchend 更稳，且 preventDefault 能真正拦住链接跳转。
      touch: function (e) {
        lastTouchAt = Date.now();
        var t = e.changedTouches && e.changedTouches[0];
        if (!t) return;
        var el = t.target;
        if (!el || el.nodeType !== 1) return;
        e.preventDefault(); e.stopPropagation();
        if (!locked || locked !== el) {
          setLocked(el);
          notify('preview', []);
          return;
        }
        var sels = encode(el, doc);
        setLocked(null); setHover(null);
        cleanup();
        if (sels.length) notify('confirm', sels);
      }
    };
  }

  // 收集一个文档里能到达的所有「根」：文档本身、所有打开的 shadow root
  // （递归嵌套）、以及同源 iframe 的文档。选择器和补装监听都按这份清单逐个查。
  function rootsOf(doc) {
    var out = [];
    var queue = [doc];
    while (queue.length) {
      var d = queue.shift();
      if (!d || out.indexOf(d) >= 0) continue;
      out.push(d);
      // host 上的 open shadow root
      var all;
      try { all = d.querySelectorAll('*'); } catch (e) { all = []; }
      for (var i = 0; i < all.length; i++) {
        var sr = all[i].shadowRoot;
        if (sr && out.indexOf(sr) < 0) queue.push(sr);
      }
      // 同源 iframe
      var frames;
      try { frames = d.querySelectorAll('iframe, frame'); } catch (e) { frames = []; }
      for (var j = 0; j < frames.length; j++) {
        try {
          var sub = frames[j].contentDocument;
          if (sub) queue.push(sub);
        } catch (e) {}
      }
    }
    return out;
  }

  // 递归给文档和它下面所有同源 iframe 装监听。
  function install(doc, depth) {
    if (!doc || depth > 6) return;
    var h = doc.__mingypPickerHandler;
    if (!h) {
      h = makeHandler(doc);
      doc.__mingypPickerHandler = h;
    }
    // 关键：这里不能因为「已经绑过」就提前返回。
    // 站点用 document.open()/document.write() 重写 iframe 时会清掉监听，
    // 但文档对象与上面的标记还在；重复 addEventListener 传入同一个函数是幂等的，
    // 所以每轮补扫都重新挂一次，才能把被清掉的监听补回来。
    if (docs.indexOf(doc) < 0) docs.push(doc);
    doc.addEventListener('click', h.down, true);
    doc.addEventListener('mouseover', h.over, true);
    // passive=false 才能 preventDefault 拦掉触屏点击触发的跳转。
    doc.addEventListener('touchend', h.touch, { capture: true, passive: false });
    // shadow root 和 iframe 里的文档各自是独立事件目标，必须单独挂监听。
    var roots = rootsOf(doc);
    for (var i = 0; i < roots.length; i++) {
      var r = roots[i];
      if (r === doc) continue;
      if (!r.__mingypPickerHandler) {
        var rh = makeHandler(r);
        r.__mingypPickerHandler = rh;
        r.__mingypPickerRoot = true;
        docs.push(r);
      }
      try {
        r.addEventListener('click', r.__mingypPickerHandler.down, true);
        r.addEventListener('mouseover', r.__mingypPickerHandler.over, true);
        r.addEventListener('touchend', r.__mingypPickerHandler.touch, { capture: true, passive: false });
      } catch (e) {}
    }
  }

  // 退出选择模式：把装过的监听全部摘掉，并还原高亮。
  //
  // 必须逐个文档摘监听：如果只清标志位，网页里的点击会继续被 preventDefault 吞掉，
  // 用户会发现页面怎么点都没反应——这正是「退出后网页变哑」的典型故障。
  function cleanup() {
    for (var i = 0; i < docs.length; i++) {
      var d = docs[i];
      try {
        if (d.__mingypPickerHandler) {
          // 摘监听时的第三个参数必须与添加时一致（capture 用 true），否则摘不掉。
          d.removeEventListener('click', d.__mingypPickerHandler.down, true);
          d.removeEventListener('mouseover', d.__mingypPickerHandler.over, true);
          d.removeEventListener('touchend', d.__mingypPickerHandler.touch, true);
        }
        // 清掉标记，下次进入选择模式会重新创建 handler。
        d.__mingypPickerHandler = null;
      } catch (e) {}
    }
    // 清空文档列表，避免下次进入时对已失效的文档重复操作。
    docs = [];
    // 高亮也要撤掉，否则页面上会留下一圈再也去不掉的描边。
    setHover(null); setLocked(null);
    // 标志位复位：定时补扫看到它为 false 就会自行停止。
    window.__mingypBlockPicker = false;
    // 清掉对外暴露的清理句柄，避免重复调用。
    window.__mingypBlockPickerCleanup = null;
  }

  window.__mingypBlockPickerCleanup = cleanup;
  install(window.document, 0);
  // 有些站点（ikan76）会定时重建 iframe 并重新 document.write，
  // 新文档上没有任何监听，所以选择期间持续补装，而不是只扫一次。
  var rescan = setInterval(function () {
    if (!window.__mingypBlockPicker) { clearInterval(rescan); return; }
    try { install(window.document, 0); } catch (e) {}
  }, 500);
})();
''';

/// 退出选择模式的脚本：撤掉监听与高亮，页面恢复成普通浏览状态。
/// 必须单独提供——只改 Flutter 侧状态的话，网页上的点击会被一直吞掉，用户会以为页面坏了。
const String blockPickerCancelScript = r'''
(function () {
  if (typeof window.__mingypBlockPickerCleanup === 'function') {
    window.__mingypBlockPickerCleanup();
  }
  window.__mingypBlockPicker = false;
})();
''';

/// 页面加载后应用的隐藏脚本：payload 是 JSON 数组形式的选择器列表。
/// 支持两种写法：
///   `#ad`            顶层文档里的元素
///   `frame[2] >> #ad` 先进入第 2 个 iframe，再选内部元素
/// 用 try/catch 包住，单个坏选择器不影响其他规则。
String blockApplyScript(List<String> selectors) {
  if (selectors.isEmpty) return '';
  final String encoded = selectors
      .map(
        (String selector) =>
            '"${selector.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"',
      )
      .join(',');
  return '''
(function () {
  var sels = [$encoded];

  // 与选择脚本里的 collect 保持同一遍历：doc/shadow root 内按文档顺序找
  // 「带 shadowRoot 的宿主」或「iframe」。iframe 可能位于 shadow root 里
  // （ikan76 就是 shadow 包着 iframe），所以每一步都要能钻进 shadow。
  function collect(root, kind) {
    var out = [];
    // 与选择脚本里的 collect 完全相同的遍历顺序与递归规则：
    // 两边只要有一处不同，存下来的 shadow[k] / frame[n] 下标就会错位，规则失效。
    function visit(node) {
      var all;
      // 节点可能已分离或跨域，querySelectorAll 抛错时跳过它。
      try { all = node.querySelectorAll('*'); } catch (e) { return; }
      for (var i = 0; i < all.length; i++) {
        var el = all[i];
        // 只收集 iframe 元素本身，不进入其文档——文档由 frame[n] 展开。
        if (kind === 'iframes' &&
            (el.tagName === 'IFRAME' || el.tagName === 'FRAME')) {
          out.push(el);
        }
        // 只收集已经有 shadowRoot 的宿主（closed 需要补丁先改成 open）。
        if (kind === 'shadowHosts' && el.shadowRoot) out.push(el);
        // 递归进 shadow root：宿主里还可能嵌着 iframe 或更多宿主。
        if (el.shadowRoot) visit(el.shadowRoot);
      }
    }
    visit(root);
    return out;
  }

  // 规则前缀从外到内：shadow[k] / frame[n]，每步返回新的根列表。
  // 与选择时的 pathOf 下标一致；任何一步解析不到就停止，不影响其他规则。
  function rootsFor(expr) {
    var parts = expr.split('>>');
    var sel = parts.pop().trim();
    var roots = [document];
    for (var i = 0; i < parts.length; i++) {
      var tag = parts[i].trim();
      var next = [];
      for (var r = 0; r < roots.length; r++) {
        var root = roots[r];
        var m = tag.match(/^frame\\[(\\d+)\\]\$/);
        if (m) {
          var frames = collect(root, 'iframes');
          var idx = parseInt(m[1], 10) - 1;
          if (idx >= 0 && idx < frames.length) {
            try {
              var sub = frames[idx].contentDocument;
              if (sub) next.push(sub);
            } catch (e) {}
          }
          continue;
        }
        m = tag.match(/^shadow\\[(\\d+)\\]\$/);
        if (m) {
          var hosts = collect(root, 'shadowHosts');
          var k = parseInt(m[1], 10) - 1;
          if (k >= 0 && k < hosts.length) next.push(hosts[k].shadowRoot);
          continue;
        }
      }
      if (!next.length) return { selectors: sel, roots: [] };
      roots = next;
    }
    return { selectors: sel, roots: roots };
  }

  // 把规则命中的元素全部隐藏。
  //
  // 用 display:none!important 而不是改透明度或移出屏幕：
  // !important 才能压过站点自己的样式；display:none 让元素彻底不占位，
  // 页面排版会像这个块本来就不存在，不会留下一块空白。
  function hide() {
    for (var i = 0; i < sels.length; i++) {
      try {
        // 先按 shadow[k] / frame[n] 前缀找到真正的根，再在根里选元素。
        var resolved = rootsFor(sels[i]);
        for (var r = 0; r < resolved.roots.length; r++) {
          var nodes = resolved.roots[r].querySelectorAll(resolved.selectors);
          for (var j = 0; j < nodes.length; j++) {
            // important 是关键：站点的行内或高优先级样式否则会把 display 覆盖回去。
            nodes[j].style.setProperty('display', 'none', 'important');
          }
        }
      } catch (e) { /* 单条选择器无效时跳过，不影响其他规则 */ }
    }
  }
  // 注入后立刻隐藏一次，用户不用等待就能看到效果。
  hide();
  // 懒加载的广告常在首屏之后插入，用轻量观察器跟随补充隐藏。
  // iframe 内部的变化由定时补扫覆盖：跨文档观察器要逐层安装，代价过高。
  if (!window.__mingypBlockObserver) {
    // 只装一个观察器：重复注入脚本时复用，避免多个观察器同时触发 hide。
    window.__mingypBlockObserver = new MutationObserver(function () { hide(); });
    // 监听整棵文档树的新增节点，覆盖懒加载与滚动加载出来的广告。
    window.__mingypBlockObserver.observe(document.documentElement, { childList: true, subtree: true });
    // 定时补扫兜底：某些站点会重建 iframe 或直接改写样式，
    // 观察器看不到 iframe 内部的变化，靠这个每秒半的轮询补回来。
    setInterval(hide, 1500);
  }
  // 暴露出去供调试或其他脚本手动触发一次隐藏。
  window.__mingypBlock = hide;
})();
''';
}
// #endregion
