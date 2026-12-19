// ─────────────────────────────────────────────────────────────
// 文件：lib/features/ledger/ledger_job_domain.dart
// 职责：求职进度纯模型与阶段规则：投递阶段、阶段中文名、面试复盘与面试时间格式。
// 对外入口：JobStage、JobApplication、JobProgressSummary、stageLabel、summarizeJobApplications。
// 取舍：全部为无副作用纯函数，不读写数据库、不申请通知权限；
//       阶段是用户手动推进的状态，不代表真实招聘系统结果；面试时间由用户填写并由页面安排提醒。
// ─────────────────────────────────────────────────────────────

// #region 模型
/// 求职阶段枚举：待投递、已投递、面试中、已录用、已结束。
enum JobStage {
  /// 意向岗位，尚未投递。
  toApply,

  /// 简历已投递，等待回复。
  applied,

  /// 进入面试流程（含笔试/一面/二面）。
  interviewing,

  /// 已收到录用。
  offered,

  /// 流程结束（拒信/放弃/已入职）。
  closed,
}

/// 阶段中文名与说明。
extension JobStageLabel on JobStage {
  /// 界面展示用中文名。
  String get label => switch (this) {
    JobStage.toApply => '待投递', // 待投递阶段中文名
    JobStage.applied => '已投递', // 已投递阶段中文名
    JobStage.interviewing => '面试中', // 面试中阶段中文名
    JobStage.offered => '已录用', // 已录用阶段中文名
    JobStage.closed => '已结束', // 已结束阶段中文名
  };

  /// 存储名转枚举；未知值回退「待投递」。
  static JobStage fromName(String? name) => JobStage.values.firstWhere(
    (JobStage stage) => stage.name == name,
    orElse: () => JobStage.toApply,
  );
}

/// 一条求职记录：公司、岗位、阶段、面试时间、复盘与备注。
class JobApplication {
  /// 构造：id 为空表示尚未落库；interviewAt 为空表示没有安排面试。
  const JobApplication({
    this.id,
    required this.company,
    required this.position,
    required this.stage,
    this.interviewAt,
    this.review = '',
    this.note = '',
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  /// 数据库主键；为空表示尚未保存。
  final int? id;

  /// 公司名称。
  final String company;

  /// 岗位名称。
  final String position;

  /// 当前阶段。
  final JobStage stage;

  /// 面试时间（毫秒时间戳）；null 表示未安排。
  final int? interviewAt;

  /// 每轮面试后的复盘文字。
  final String review;

  /// 备注（薪资期望、投递渠道等）。
  final String note;

  /// 创建时间毫秒时间戳。
  final int createdAt;

  /// 最近更新时间毫秒时间戳。
  final int updatedAt;
}

/// 求职进度汇总：各阶段条数与总数、待面试数量。
class JobProgressSummary {
  /// 构造：所有计数由同一批记录算出。
  const JobProgressSummary({
    required this.total,
    required this.toApplyCount,
    required this.appliedCount,
    required this.interviewingCount,
    required this.offeredCount,
    required this.closedCount,
    required this.upcomingInterviewCount,
  });

  /// 总记录数。
  final int total;
  final int toApplyCount;
  final int appliedCount;
  final int interviewingCount;
  final int offeredCount;
  final int closedCount;

  /// 已安排且时间在 [now] 之后的面试数。
  final int upcomingInterviewCount;
}
// #endregion

// #region 纯规则
/// 阶段中文名（顶层函数，便于界面直接调用）。
String stageLabel(JobStage stage) => stage.label;

/// 汇总求职记录：按阶段计数并统计未来面试数。
JobProgressSummary summarizeJobApplications(
  Iterable<JobApplication> jobs, {
  required DateTime now,
}) {
  int toApply = 0, applied = 0, interviewing = 0, offered = 0, closed = 0;
  int upcoming = 0;
  final int nowMs = now.millisecondsSinceEpoch;
  // 逐条归类阶段；面试时间为空或已过不计入待面试。
  for (final JobApplication job in jobs) {
    switch (job.stage) {
      case JobStage.toApply: // 待投递计数
        toApply++;
      case JobStage.applied: // 已投递计数
        applied++;
      case JobStage.interviewing: // 面试中计数
        interviewing++;
      case JobStage.offered: // 已录用计数
        offered++;
      case JobStage.closed: // 已结束计数
        closed++;
    }
    // 只有安排在未来且尚未结束的阶段才计入待面试。
    final int? interview = job.interviewAt;
    if (interview != null && // 仅统计未来且未结束的面试
        interview > nowMs &&
        job.stage != JobStage.closed &&
        job.stage != JobStage.offered) {
      upcoming++;
    }
  }
  return JobProgressSummary(
    total: toApply + applied + interviewing + offered + closed,
    toApplyCount: toApply,
    appliedCount: applied,
    interviewingCount: interviewing,
    offeredCount: offered,
    closedCount: closed,
    upcomingInterviewCount: upcoming,
  );
}
// #endregion
