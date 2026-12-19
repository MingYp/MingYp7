// ─────────────────────────────────────────────────────────────
// 文件：lib/features/checkin/flashcard_page.dart
// 职责：记忆卡片列表、新建/编辑/删除卡片，以及翻面自测并安排下次复习。
// 对外入口：FlashcardPage。
// 取舍：列表按到期日排序并标出今天到期的卡片；自测先只显示正面，翻面后才出现「记住/没记住」，
//       避免看到答案后再凭印象选择；复习结果写入数据库成功才返回列表。
// ─────────────────────────────────────────────────────────────

import 'package:flutter/material.dart';

import 'flashcard_domain.dart';
import 'flashcard_repository.dart';

// #region 列表页
/// 记忆卡片列表页。
class FlashcardPage extends StatefulWidget {
  /// 构造：页面无外部参数，卡片列表与加载状态由本页持有。
  const FlashcardPage({super.key});

  /// 创建卡片列表状态，打开后异步读取本机卡片。
  @override
  State<FlashcardPage> createState() => _FlashcardPageState();
}

/// 卡片列表页的状态：全部卡片、加载与保存互斥标记。
class _FlashcardPageState extends State<FlashcardPage> {
  List<Flashcard> _cards = <Flashcard>[];
  bool _loading = true;
  bool _busy = false;

  /// 页面创建后读取本机全部卡片。
  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 从数据库重新读取卡片列表并刷新界面；失败时结束加载并提示。
  Future<void> _load() async {
    // 读库失败时结束加载并提示用户，不把错误显示成没有卡片。
    try {
      final List<Flashcard> cards = await FlashcardRepository.list();
      // 读取期间页面可能已关闭，此时不再更新 State。
      if (!mounted) return;
      // 读取成功后写入卡片列表并结束加载提示。
      setState(() {
        _cards = cards;
        _loading = false;
      });
    } catch (_) {
      // 读取失败不显示为空列表，结束加载并提示用户稍后重试。
      if (!mounted) return;
      // 结束加载提示，用户可稍后重新进入或重试。
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('记忆卡片读取失败，请稍后重试')),
      );
    }
  }

  /// 新建或编辑卡片：弹窗返回非空的正反面文字后才写入数据库。
  Future<void> _edit([Flashcard? card]) async {
    // 保存进行中不叠加编辑弹窗，避免同一张卡片被并发修改。
    if (_busy) return;
    final (String, String)? result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _FlashcardEditorDialog(
        front: card?.front ?? '',
        back: card?.back ?? '',
        isNew: card == null,
      ),
    );
    // 用户取消弹窗时不做任何修改。
    if (result == null || !mounted) return;
    // 标记正在保存，禁用新建与编辑按钮避免重复提交。
    setState(() => _busy = true);
    // 写入失败时保留数据库原样，恢复按钮并提示用户重试。
    try {
      // 新建与编辑分开调用：编辑保留原复习进度，新建立即到期。
      if (card == null) {
        await FlashcardRepository.add(
          front: result.$1,
          back: result.$2,
          today: DateTime.now(),
        );
      // 编辑已有卡片：只更新正反面，不重置复习进度与到期日。
      } else {
        await FlashcardRepository.update(
          id: card.id!,
          front: result.$1,
          back: result.$2,
        );
      }
      await _load();
      // 保存期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(card == null ? '已新建卡片' : '已保存修改')),
      );
    } catch (_) {
      // 写入失败时保留数据库原样，恢复按钮并提示用户重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('保存卡片失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 删除一张卡片：先经确认，再按主键删除并刷新列表。
  Future<void> _delete(Flashcard card) async {
    final int? id = card.id;
    // 尚未保存的卡片没有主键，也无需删除。
    if (_busy || id == null) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除这张卡片？'),
        content: Text('正面：${card.front}\n删除后复习进度也会丢失，不可恢复。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    // 用户取消或返回时不做任何修改。
    if (confirmed != true || !mounted) return;
    // 确认删除后锁定操作，避免重复点击多次删除。
    setState(() => _busy = true);
    // 删除失败时保留原列表，恢复按钮并提示用户稍后重试。
    try {
      await FlashcardRepository.delete(id);
      await _load();
      // 删除期间页面可能已关闭，此时不再使用失效的 context。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已删除卡片')),
      );
    } catch (_) {
      // 删除失败时保留原列表，恢复按钮并提示用户稍后重试。
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除失败，请稍后重试')),
      );
    } finally {
      // 成功或失败都恢复操作按钮可用状态。
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 打开自测页；返回 true 表示已经记录了一次复习，需要重新读取到期日。
  Future<void> _review(Flashcard card) async {
    // 保存进行中或卡片尚未落库时不能开始自测。
    if (_busy || card.id == null) return;
    final bool? reviewed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(builder: (_) => _FlashcardReviewPage(card: card)),
    );
    // 只有确实记录了复习结果才刷新，取消自测不改变列表。
    if (reviewed == true && mounted) await _load();
  }

  /// 页面布局：今日待复习摘要 + 全部卡片列表（到期日早的在前）。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final DateTime today = DateTime.now();
    final List<Flashcard> due = _cards
        .where((Flashcard card) => card.isDue(today))
        .toList(growable: false);
    return Scaffold(
      appBar: AppBar(
        title: const Text('记忆卡片'),
        actions: <Widget>[
          IconButton(
            tooltip: '新建卡片',
            onPressed: _busy ? null : () => _edit(),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          // 读取本机卡片期间显示细进度条，不阻塞页面框架展示。
          if (_loading) const LinearProgressIndicator(),
          Card(
            margin: const EdgeInsets.only(bottom: 12),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '今天待复习 ${due.length} 张',
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '全部 ${_cards.length} 张 · 点击卡片开始自测',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // 没有卡片时给出引导，避免空白页面像加载失败。
          if (!_loading && _cards.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('还没有记忆卡片，点右上角加号新建一张。'),
            )
          else
            // 每张卡片一行：到期状态写在副标题里，编辑与删除按钮在右侧。
            for (final Flashcard card in _cards)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  leading: Icon(
                    card.isDue(today)
                        ? Icons.notifications_active_outlined
                        : Icons.quiz_outlined,
                  ),
                  title: Text(
                    card.front,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '下次复习 ${card.dueDate} · 已复习 ${card.reviewCount} 次${card.isDue(today) ? ' · 今天到期' : ''}',
                  ),
                  onTap: _busy ? null : () => _review(card),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        tooltip: '编辑卡片',
                        onPressed: _busy ? null : () => _edit(card),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      IconButton(
                        tooltip: '删除卡片',
                        onPressed: _busy ? null : () => _delete(card),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
              ),
          const SizedBox(height: 12),
          Text(
            '自测时先看正面回想，再翻面核对。记住后间隔依次为 1、2、4、7、15、30 天，没记住则明天再出现。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 自测页
/// 单张卡片的翻面自测页：结果保存成功后返回 true。
class _FlashcardReviewPage extends StatefulWidget {
  /// 构造：传入要自测的卡片快照，页面不再重新读取其他卡片。
  const _FlashcardReviewPage({required this.card});

  /// 待自测的卡片，其 id 必须已存在。
  final Flashcard card;

  /// 创建自测状态，初始只显示正面。
  @override
  State<_FlashcardReviewPage> createState() => _FlashcardReviewPageState();
}

/// 自测页的状态：是否已翻面与是否正在保存。
class _FlashcardReviewPageState extends State<_FlashcardReviewPage> {
  bool _showBack = false;
  bool _busy = false;

  /// 记录本次复习结果并返回列表；保存失败时留在本页允许重试。
  Future<void> _finish(FlashcardReview review) async {
    // 保存进行中不重复提交，避免同一张卡片被连续安排两次。
    if (_busy) return;
    // 标记正在保存，禁用两个判断按钮防止同一张卡片被重复安排。
    setState(() => _busy = true);
    // 写入失败时恢复按钮可用状态，保留当前翻面状态供用户重试。
    try {
      await FlashcardRepository.recordReview(
        id: widget.card.id!,
        review: review,
      );
      // 保存成功后才返回列表，并带回 true 让列表重新读取到期日。
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (_) {
      // 写入失败时恢复按钮可用状态，保留当前翻面状态供用户重试。
      if (!mounted) return;
      // 恢复两个判断按钮可用状态，允许用户重新选择或重试。
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('复习结果保存失败，请稍后重试')),
      );
    }
  }

  /// 页面布局：正面问题 + 翻面按钮或背面答案与两个自测结果按钮。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final DateTime today = DateTime.now();
    final FlashcardReview remembered = reviewFlashcard(
      stage: widget.card.stage,
      remembered: true,
      today: today,
    );
    final FlashcardReview forgotten = reviewFlashcard(
      stage: widget.card.stage,
      remembered: false,
      today: today,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('自测')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    '正面 · 问题',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    widget.card.front,
                    style: theme.textTheme.titleLarge,
                  ),
                  const Divider(height: 32),
                  // 翻面前不显示答案与判断按钮，避免先看到答案再选择。
                  if (!_showBack)
                    FilledButton.icon(
                      onPressed: _busy
                          ? null
                          : () {
                              // 用户点击翻面后显示背面与判断按钮。
                              setState(() => _showBack = true);
                            },
                      icon: const Icon(Icons.flip),
                      label: const Text('翻面看答案'),
                    )
                  else ...<Widget>[
                    Text(
                      '背面 · 答案',
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SelectableText(
                      widget.card.back,
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 20),
                    Text(
                      '这次记住了吗？按真实回想结果选择：',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: OutlinedButton(
                            // 没记住：重置连续次数，明天再出现。
                            onPressed: _busy ? null : () => _finish(forgotten),
                            child: const Text('没记住\n明天再来'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton(
                            // 记住了：按当前连续次数取间隔并延长下次到期日。
                            onPressed: _busy ? null : () => _finish(remembered),
                            child: Text(
                              '记住了\n${remembered.intervalDays} 天后复习',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '记住后复习间隔依次为 1、2、4、7、15、30 天；没记住则明天再出现。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
// #endregion

// #region 编辑弹窗
/// 卡片编辑弹窗：只负责收集并校验正反面文字，保存动作交给列表页。
class _FlashcardEditorDialog extends StatefulWidget {
  /// 构造：传入初始正反面文字与是否为新建，便于切换标题。
  const _FlashcardEditorDialog({
    required this.front,
    required this.back,
    required this.isNew,
  });

  /// 正面初始文字；新建时为空串。
  final String front;

  /// 背面初始文字；新建时为空串。
  final String back;

  /// 是否为新建卡片，只影响弹窗标题。
  final bool isNew;

  /// 创建弹窗状态，由它持有两个输入控制器。
  @override
  State<_FlashcardEditorDialog> createState() => _FlashcardEditorDialogState();
}

/// 卡片编辑弹窗的状态：正反面输入控制器与校验错误。
class _FlashcardEditorDialogState extends State<_FlashcardEditorDialog> {
  late final TextEditingController _front = TextEditingController(
    text: widget.front,
  );
  late final TextEditingController _back = TextEditingController(
    text: widget.back,
  );
  String? _error;

  /// 释放两个输入控制器；它们由本 State 创建，关闭弹窗时必须自己释放。
  @override
  void dispose() {
    _front.dispose();
    _back.dispose();
    super.dispose();
  }

  /// 校验并把清理后的正反面文字返回给列表页；不合法时只在弹窗内提示。
  void _submit() {
    final String front = _front.text.trim();
    final String back = _back.text.trim();
    // 两面都不能为空，否则自测时无法提问或核对答案。
    if (front.isEmpty || back.isEmpty) {
      // 正反面有空时在弹窗内提示，不关闭弹窗也不写入数据库。
      setState(() => _error = '正面问题和背面答案都不能为空');
      return;
    }
    // 单面最多 2000 字，超出时提示用户缩短而不是截断内容。
    if (front.length > 2000 || back.length > 2000) {
      // 内容超长时在弹窗内提示，保留输入让用户自行缩短。
      setState(() => _error = '单面内容最多 2000 个字符');
      return;
    }
    Navigator.of(context).pop((front, back));
  }

  /// 弹窗布局：正反面两个多行输入框与错误提示。
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.isNew ? '新建记忆卡片' : '编辑卡片'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              controller: _front,
              maxLength: 2000,
              minLines: 2,
              maxLines: 5,
              onChanged: (_) => setState(() {}), // 正面输入变化时刷新字数计数
              decoration: const InputDecoration(
                labelText: '正面（问题）',
                hintText: '例如：Python 中列表和元组有什么区别？',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _back,
              maxLength: 2000,
              minLines: 2,
              maxLines: 6,
              onChanged: (_) => setState(() {}), // 背面输入变化时刷新字数计数
              decoration: const InputDecoration(
                labelText: '背面（答案）',
                hintText: '写下要点，翻面时对照自测',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            // 有校验错误时才显示提示，正常输入不占额外高度。
            if (_error != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
// #endregion
