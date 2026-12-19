// 职责：应用组合层调用各模块自己的搜索接口；入口GlobalSearchSources，不直接访问业务数据库。
// 取舍：显式搜索才加载，各来源独立分页；本批不建跨库索引、不扫描整本书或离线正文。
import '../toolbox/app_search_domain.dart';
import '../features/notes/notes_repository.dart';
import '../features/ebook/ebook_repository.dart';
import '../features/calc/calc_saved_repository.dart';
import '../features/table/table_repository.dart';
import '../features/browser/browser_repository.dart';
import '../features/browser/browser_reader_store.dart';
import '../features/ledger/ledger_repository.dart';
import '../features/ledger/ledger_domain.dart';
import '../features/checkin/checkin_repository.dart';
import '../features/checkin/day_memory_domain.dart';
import '../features/checkin/day_memory_repository.dart';
import '../features/timer/alarm_repository.dart';
import '../features/timer/alarm_domain.dart';
import '../features/timer/timer_preset_repository.dart';
import '../features/timer/timer_preset_domain.dart';

// 搜索每页最多返回的条数；统一分页口径，避免某来源一次返回过多摘要。
const int _searchPageSize = 50;

/// 把分钟数格式化为「HH:mm」；只用于搜索结果摘要。
String _searchClockLabel(int minutes) {
  final String hour = (minutes ~/ 60).toString().padLeft(2, '0');
  final String minute = (minutes % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}

/// 把秒数格式化为「X小时Y分Z秒」的可读时长，省略为零的高位。
String _searchDurationLabel(int totalSeconds) {
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  final List<String> parts = <String>[];
  // 只有非零部分才显示，避免出现「0小时0分30秒」这类冗余文字。
  if (hours > 0) parts.add('$hours小时');
  // 分钟为 0 时不单独显示「0分」，保持摘要简短。
  if (minutes > 0) parts.add('$minutes分');
  // 秒为非零或前面没有更高单位（不足一分钟）时显示秒。
  if (seconds > 0 || parts.isEmpty) parts.add('$seconds秒');
  return parts.join();
}

/// 把闹钟重复掩码写成简短中文；127 为每天，0 为单次，其余为每周若干天。
String _alarmRepeatLabel(int mask) {
  // 每天都响是 7 位全为 1 的掩码，单独给出最短说明。
  if (mask == 127) return '每天';
  // 掩码为 0 表示只响一次。
  if (mask == 0) return '单次';
  const List<String> names = <String>['一', '二', '三', '四', '五', '六', '日'];
  final List<String> days = <String>[];
  // 逐位检查周一至周日，收集被选中的星期。
  for (int index = 0; index < 7; index++) {
    // 第 index 位为 1 说明该星期启用。
    if ((mask & (1 << index)) != 0) days.add('周${names[index]}');
  }
  return days.join('、');
}

/// 搜索仅返回摘要与身份，各模块继续拥有其原存储和错误边界。
abstract final class GlobalSearchSources {
  /// 所有分支由同一已提交关键词驱动，追加使用该来源返回的next游标。
  static Future<AppSearchBatch> search(
    AppSearchSource source,
    String query,
    int offset,
  ) async {
    switch (source) {
      // 笔记沿用真实扫描游标，无法读取正文不冒充已匹配条目。
      case AppSearchSource.notes:
        final page = await NotesRepository.loadSummaryPage(
          keyword: query,
          offset: offset,
        );
        final failures = page.activeNotes
            .where((note) => note.contentError != null)
            .length;
        return AppSearchBatch(
          hits: [
            // 笔记只交换本批摘要，真实扫描游标另由仓库返回。
            for (final note in page.activeNotes)
              // 正文无法读取的候选不当作确认匹配，同时保留来源不完整提示。
              if (note.contentError == null)
                AppSearchHit(
                  source: source,
                  id: '${note.id}',
                  title: note.title,
                  excerpt: appSearchExcerpt(note.content),
                ),
          ],
          next: page.nextOffset,
          more: page.hasMore,
          notice: failures == 0 ? null : '本批$failures篇正文读取异常，未计为匹配；可重试该来源',
        );
      // 书名只查元数据，不为全局结果解析EPUB/TXT或切换听书租约。
      case AppSearchSource.books:
        final rows = await EbookRepository.listBooks(
          query: query,
          limit: 80,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 书名结果只附已保存章节数，不为摘要解析整本书。
            for (final book in rows)
              AppSearchHit(
                source: source,
                id: '${book.id}',
                title: book.title,
                excerpt: '${book.format.toUpperCase()} · ${book.chapterCount}章',
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 80,
        );
      // 批注沿用原字面且区分大小写规则，已删除内容不进入统一结果。
      case AppSearchSource.annotations:
        final rows = await EbookRepository.searchAnnotations(
          query: query,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 批注命中保留原书和批注双身份，打开时可核对所属关系。
            for (final hit in rows)
              AppSearchHit(
                source: source,
                id: '${hit.annotation.id}',
                ownerId: hit.annotation.bookId,
                title:
                    '${hit.bookTitle} · 第${hit.annotation.chapterIndex + 1}章',
                excerpt: appSearchExcerpt(
                  '${hit.annotation.quote}\n${hit.annotation.note}',
                ),
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 80,
        );
      // 收藏结果仍是当时快照，不自动重算表达式。
      case AppSearchSource.calculations:
        final rows = await CalcSavedRepository.list(
          query: query,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 计算单摘要来自当时表达式和结果，不在统一搜索自动求值。
            for (final item in rows)
              AppSearchHit(
                source: source,
                id: '${item.id}',
                title: item.title,
                excerpt: appSearchExcerpt(
                  '${item.expression} = ${item.result}\n${item.note}',
                ),
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 100,
        );
      // 表格名称搜索不读单元格或恢复草稿，点开后再加载完整文档。
      case AppSearchSource.tables:
        final rows = await TableRepository.searchNames(query, offset: offset);
        return AppSearchBatch(
          hits: [
            // 表格命中只映射名称与类型，单元格和恢复草稿按需点开才读。
            for (final row in rows)
              AppSearchHit(
                source: source,
                id: '${row['id']}',
                title: row['name'] as String,
                excerpt: row['kind'] == 'schedule' ? '课程表' : '自由表格',
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 80,
        );
      // 收藏只查用户保存的标题和网址，不读取浏览历史或Cookie。
      case AppSearchSource.bookmarks:
        final rows = await BrowserRepository.listBookmarks(
          query: query,
          limit: 80,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 收藏摘要只取保存的网址和标题，搜索本身不触发网页访问。
            for (final item in rows)
              AppSearchHit(
                source: source,
                id: '${item.id}',
                title: item.title.isEmpty ? item.url : item.title,
                excerpt: appSearchExcerpt(item.url),
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 80,
        );
      // 离线只查摘要，打开前不读正文块，也不发起网络请求。
      case AppSearchSource.offline:
        final rows = await BrowserReaderStore.list(
          query: query,
          limit: 80,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 离线摘要只包含名称和原网址，正文块继续留在原模块按需读取。
            for (final item in rows)
              AppSearchHit(
                source: source,
                id: item.url,
                title: item.title.isEmpty ? item.url : item.title,
                excerpt: appSearchExcerpt(item.url),
              ),
          ],
          next: offset + rows.length,
          more: rows.length == 80,
        );
      // 记账流水只查备注、分类名与账户名，不读截图附件或汇总金额。
      case AppSearchSource.ledgerEntries:
        final rows = await LedgerRepository.searchEntries(
          query,
          limit: _searchPageSize,
          offset: offset,
        );
        return AppSearchBatch(
          hits: [
            // 每条流水摘要给出类型、金额、分类、日期与可选备注，身份为主键。
            for (final EntryRecord entry in rows)
              AppSearchHit(
                source: source,
                id: '${entry.id}',
                title:
                    '${entry.isIncome ? '收入' : '支出'} ${centsToDisplay(entry.amountCents)} 元 · ${entry.category}',
                excerpt: appSearchExcerpt(
                  '${entry.date}${entry.accountName == null ? '' : ' · ${entry.accountName}'}'
                  '${entry.note.isEmpty ? '' : ' · ${entry.note}'}',
                ),
              ),
          ],
          next: offset + rows.length,
          more: rows.length == _searchPageSize,
        );
      // 打卡项目按名称不区分大小写过滤；包含归档项目，摘要注明归档状态。
      case AppSearchSource.checkinItems:
        final all = await CheckinRepository.listItems();
        final lower = query.toLowerCase();
        final matched = <CheckinItem>[
          // 名称包含关键词的项目才进入结果，保持列表原有排序。
          for (final CheckinItem item in all)
            // 不区分大小写比较项目名称。
            if (item.name.toLowerCase().contains(lower)) item,
        ];
        final page = _slice(matched, offset);
        return AppSearchBatch(
          hits: [
            // 摘要给出周期、置顶与归档状态，打开时按原主键定位。
            for (final CheckinItem item in page)
              AppSearchHit(
                source: source,
                id: '${item.id}',
                title: item.name,
                excerpt: appSearchExcerpt(
                  '${item.schedule.label}${item.isPinned ? ' · 置顶' : ''}${item.isArchived ? ' · 已归档' : ''}',
                ),
              ),
          ],
          next: offset + page.length,
          more: offset + page.length < matched.length,
        );
      // 纪念日与倒数日只匹配名称，摘要给出基准日期与重复规则。
      case AppSearchSource.anniversaries:
        final all = await DayMemoryRepository.list();
        final lower = query.toLowerCase();
        final matched = <DayMemory>[
          // 名称包含关键词（不区分大小写）的事件才进入结果。
          for (final DayMemory item in all)
            // 名称命中即保留该日期事件。
            if (item.name.toLowerCase().contains(lower)) item,
        ];
        final page = _slice(matched, offset);
        return AppSearchBatch(
          hits: [
            // 摘要说明是否每年重复以及是否按农历周年。
            for (final DayMemory item in page)
              AppSearchHit(
                source: source,
                id: '${item.id}',
                title: item.name,
                excerpt: appSearchExcerpt(
                  '${item.date} · ${!item.annual ? '一次性' : (item.lunar ? '农历每年重复' : '每年重复')}',
                ),
              ),
          ],
          next: offset + page.length,
          more: offset + page.length < matched.length,
        );
      // 闹钟按名称或时间文本匹配；结果不带响铃音频或系统调度状态细节。
      case AppSearchSource.alarms:
        final snapshot = await AlarmRepository.snapshot();
        final lower = query.toLowerCase();
        final matched = <AlarmEntry>[
          // 名称或 HH:mm 时间包含关键词（不区分大小写）的闹钟进入结果。
          for (final AlarmEntry alarm in snapshot.alarms)
            // 名称、时间文本或分钟数任一命中即进入结果。
            if (alarm.label.toLowerCase().contains(lower) ||
                _searchClockLabel(alarm.minutes).contains(lower) ||
                '${alarm.minutes}'.contains(lower))
              alarm,
        ];
        final page = _slice(matched, offset);
        return AppSearchBatch(
          hits: [
            // 摘要给出时间、重复规则与开关状态，打开后进入时间模块闹钟页。
            for (final AlarmEntry alarm in page)
              AppSearchHit(
                source: source,
                id: '${alarm.id}',
                title: alarm.label.isEmpty ? '闹钟' : alarm.label,
                excerpt: appSearchExcerpt(
                  '${_searchClockLabel(alarm.minutes)} · ${_alarmRepeatLabel(alarm.weekdayMask)}${alarm.enabled ? '' : ' · 已关闭'}',
                ),
              ),
          ],
          next: offset + page.length,
          more: offset + page.length < matched.length,
        );
      // 倒计时预设按名称匹配，摘要只显示预设时长，不触发任何计时。
      case AppSearchSource.countdowns:
        final all = await TimerPresetRepository.list();
        final lower = query.toLowerCase();
        final matched = <TimerPreset>[
          // 预设名称包含关键词（不区分大小写）才进入结果。
          for (final TimerPreset preset in all)
            // 名称命中即保留该预设。
            if (preset.name.toLowerCase().contains(lower)) preset,
        ];
        final page = _slice(matched, offset);
        return AppSearchBatch(
          hits: [
            // 摘要显示原时长；打开后仅进入倒计时页，不自动开始。
            for (final TimerPreset preset in page)
              AppSearchHit(
                source: source,
                id: '${preset.id}',
                title: preset.name,
                excerpt: appSearchExcerpt(
                  _searchDurationLabel(preset.duration.totalSeconds),
                ),
              ),
          ],
          next: offset + page.length,
          more: offset + page.length < matched.length,
        );
    }
  }

  /// 对内存过滤后的结果按统一页大小切片，越界的 offset 返回空页而不是抛错。
  static List<T> _slice<T>(List<T> items, int offset) {
    // 负偏移按 0 处理，避免 substring 风格的下标异常。
    final int start = offset < 0 ? 0 : offset;
    // 起点超过列表长度说明没有更多结果，返回空页。
    if (start >= items.length) return <T>[];
    final int end = (start + _searchPageSize).clamp(0, items.length).toInt();
    return items.sublist(start, end);
  }
}
