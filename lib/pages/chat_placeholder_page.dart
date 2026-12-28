// ─────────────────────────────────────────────────────────────
// 文件：lib/pages/chat_placeholder_page.dart
// 职责：底部「对话」Tab 的占位页：液态玻璃风格空状态，为后续 AI 对话功能预留位置。
// 对外入口：ChatPlaceholderPage。
// 取舍：本阶段只做 UI 壳层，不发网络请求、不建对话数据库、不读取任何模型配置；
//       首页「开始对话」按钮切到本 Tab，后续接入 AI 时在本页内部替换即可。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import '../theme/liquid_glass.dart';

/// 对话占位页：居中玻璃卡说明「AI 对话即将上线」。
class ChatPlaceholderPage extends StatelessWidget {
  /// 无参构造，页面不持有任何状态。
  const ChatPlaceholderPage({super.key});

  /// 构建标题、居中玻璃说明卡与底部为悬浮导航留白。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final LiquidGlassPalette palette = LiquidGlassPalette.of(context);
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 120),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // 标题与其它 Tab 保持同一字号字重。
            Text(
              '对话',
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: GlassPanel(
                    blur: true,
                    borderRadius: 28,
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        // 蓝紫渐变圆形图标，呼应首页智能助手主卡的配色。
                        Container(
                          width: 64,
                          height: 64,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: <Color>[Color(0xFF9DB4FF), Color(0xFF8C6CF2)],
                            ),
                          ),
                          child: const Icon(
                            Icons.auto_awesome,
                            color: Colors.white,
                            size: 30,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'AI 对话即将上线',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '以后可以在这里直接和 AI 聊天，并让它帮你生成休闲小游戏。',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: palette.textSecondary,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
