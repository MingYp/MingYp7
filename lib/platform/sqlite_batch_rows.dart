// ─────────────────────────────────────────────────────────────
// 职责：给 sqflite 批量只读结果提供类型边界，不修改或缓存查询内容。
// 对外入口：sqliteBatchRows；仓库仍决定事务及每条查询的排序和范围。
// 取舍：无效的结果形状直接报错，不能把查询失败伪装成空列表。
// ─────────────────────────────────────────────────────────────

/// 取批次中指定 SELECT 的行集合；按入队顺序对应，不吞掉坏数据错误。
List<Map<String, Object?>> sqliteBatchRows(List<Object?> results, int index) =>
    (results[index] as List<Object?>).cast<Map<String, Object?>>();
