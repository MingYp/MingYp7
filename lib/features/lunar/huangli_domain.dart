// ─────────────────────────────────────────────────────────────
// 文件：lib/features/lunar/huangli_domain.dart
// 职责：按公历日期查询传统黄历（宜忌、冲煞、值神、建除十二神、纳音、吉凶神煞、彭祖百忌、胎神等）的只读计算。
// 对外入口：HuangliInfo、huangliOf。
// 取舍：底层沿用纯 Dart 库 lunar（6tail）的历法规则，不自行编写易出错的神煞表；
//       支持年份与现有农历查表保持一致（1900–2100），超出范围返回 null 让界面直接隐藏，
//       全部离线计算，不依赖网络、时区、权限或数据库。
// ─────────────────────────────────────────────────────────────

import 'package:lunar/lunar.dart' as lunar;

// #region 数据模型
/// 某一天的传统黄历信息，全部为只读原始字段，展示文案由界面层拼装。
class HuangliInfo {
  /// 构造：各字段均来自同一日期的黄历换算结果，集合字段是不可变列表。
  const HuangliInfo({
    required this.yearGanZhi,
    required this.monthGanZhi,
    required this.dayGanZhi,
    required this.zodiac,
    required this.naYin,
    required this.zhiXing,
    required this.tianShen,
    required this.tianShenType,
    required this.tianShenLuck,
    required this.yi,
    required this.ji,
    required this.chongSha,
    required this.caiShen,
    required this.xiShen,
    required this.fuShen,
    required this.jiShen,
    required this.xiongSha,
    required this.pengZu,
    required this.taiShen,
    required this.xiu,
    required this.xiuLuck,
  });

  /// 年柱干支（以立春为界），例如「丙午」。
  final String yearGanZhi;

  /// 月柱干支（按节气定月），例如「庚子」。
  final String monthGanZhi;

  /// 日柱干支，例如「戊辰」。
  final String dayGanZhi;

  /// 年生肖（与立春年柱一致），例如「马」。
  final String zodiac;

  /// 日柱纳音五行，例如「大林木」。
  final String naYin;

  /// 建除十二神（建、除、满、平、定、执、破、危、成、收、开、闭）之一。
  final String zhiXing;

  /// 值神名称，例如「天牢」。
  final String tianShen;

  /// 值神类别：「黄道」或「黑道」。
  final String tianShenType;

  /// 值神吉凶：「吉」或「凶」。
  final String tianShenLuck;

  /// 当日宜做的事项（用「、」分隔展示）。
  final List<String> yi;

  /// 当日忌做的事项（用「、」分隔展示）。
  final List<String> ji;

  /// 冲煞一句话，例如「冲狗(壬戌)煞南」。
  final String chongSha;

  /// 财神方位。
  final String caiShen;

  /// 喜神方位。
  final String xiShen;

  /// 福神方位。
  final String fuShen;

  /// 吉神宜趋名称列表。
  final List<String> jiShen;

  /// 凶煞宜忌名称列表。
  final List<String> xiongSha;

  /// 彭祖百忌两句话，例如「戊不受田田主不祥；辰不哭泣必主重丧」。
  final String pengZu;

  /// 胎神占方，例如「房床栖 外正南」。
  final String taiShen;

  /// 二十八宿星名，例如「虚」。
  final String xiu;

  /// 二十八宿吉凶：「吉」或「凶」。
  final String xiuLuck;
}
// #endregion

// #region 黄历查询
/// 查询某天的黄历信息；超出 1900–2100 年或换算失败时返回 null，调用方据此隐藏黄历区块。
HuangliInfo? huangliOf(DateTime date) {
  // 范围与 lunar_domain.toLunar 保持一致，避免农历行已隐藏而黄历仍显示不一致。
  if (date.year < 1900 || date.year > 2100) return null;
  // 只取年月日并按本地零点构造，时分秒不影响日柱与各项宜忌。
  final DateTime day = DateTime(date.year, date.month, date.day);
  try {
    // 库内部按公历构造农历对象，所有黄历字段都由同一对象派生，保证同一天数据一致。
    final lunar.Lunar lunarDay = lunar.Lunar.fromDate(day);
    // 把库返回的可变列表复制成不可变列表，避免界面或调用方意外改到库内缓存。
    final List<String> yi = List<String>.unmodifiable(lunarDay.getDayYi());
    final List<String> ji = List<String>.unmodifiable(lunarDay.getDayJi());
    final List<String> jiShen =
        List<String>.unmodifiable(lunarDay.getDayJiShen());
    final List<String> xiongSha =
        List<String>.unmodifiable(lunarDay.getDayXiongSha());
    return HuangliInfo(
      // 黄历年柱与生肖按立春切换，月柱按节气切换，与通行老黄历口径一致。
      yearGanZhi: lunarDay.getYearInGanZhiByLiChun(),
      monthGanZhi: lunarDay.getMonthInGanZhiExact(),
      dayGanZhi: lunarDay.getDayInGanZhi(),
      zodiac: lunarDay.getYearShengXiaoByLiChun(),
      naYin: lunarDay.getDayNaYin(),
      zhiXing: lunarDay.getZhiXing(),
      tianShen: lunarDay.getDayTianShen(),
      tianShenType: lunarDay.getDayTianShenType(),
      tianShenLuck: lunarDay.getDayTianShenLuck(),
      yi: yi,
      ji: ji,
      // 冲煞按传统黄历写法拼成「冲生肖(干支)煞方位」，比库里的括号描述更直观。
      chongSha: '冲${lunarDay.getDayChongShengXiao()}'
          '(${lunarDay.getDayChongGan()}${lunarDay.getDayChong()})'
          '煞${lunarDay.getDaySha()}',
      caiShen: lunarDay.getDayPositionCaiDesc(),
      xiShen: lunarDay.getDayPositionXiDesc(),
      fuShen: lunarDay.getDayPositionFuDesc(),
      jiShen: jiShen,
      xiongSha: xiongSha,
      // 天干与地支两句彭祖百忌都保留，中间用分号分隔便于阅读。
      pengZu: '${lunarDay.getPengZuGan()}；${lunarDay.getPengZuZhi()}',
      taiShen: lunarDay.getDayPositionTai(),
      xiu: lunarDay.getXiu(),
      xiuLuck: lunarDay.getXiuLuck(),
    );
  } catch (_) {
    // 任何历法换算异常都按「无黄历」处理，日历其余内容不受影响。
    return null;
  }
}
// #endregion
