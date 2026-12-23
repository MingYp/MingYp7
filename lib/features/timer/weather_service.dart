// 文件职责：按用户手选城市从 Open-Meteo 读取短期逐日天气，不申请定位权限。
// 对外入口：WeatherPlace、WeatherDay、WeatherService；免费数据须在界面标注 Open-Meteo。
import 'dart:convert';
import 'dart:io';

/// 可由地名搜索结果构造的城市坐标，避免在应用内猜测城市位置。
class WeatherPlace {
  /// 保存名称、经纬度与上级行政区供用户辨认同名城市。
  const WeatherPlace({
    required this.name,
    required this.latitude,
    required this.longitude,
    this.region = '',
  });
  final String name;
  final double latitude;
  final double longitude;
  final String region;
}

/// 单日天气摘要，温度单位固定为摄氏度以适配本地日常阅读。
class WeatherDay {
  /// 创建服务返回的日期与天气字段。
  const WeatherDay({
    required this.date,
    required this.code,
    required this.minimum,
    required this.maximum,
  });
  final DateTime date;
  final int code;
  final double minimum;
  final double maximum;
}

/// 单小时预报完整记录，字段直接对应 Open-Meteo 小时序列。
class WeatherHour {
  /// 保存完整逐小时指标，避免界面层自行猜测缺失的雨雪或风况数据。
  const WeatherHour({
    required this.time,
    required this.code,
    required this.temperature,
    required this.precipitationProbability,
    required this.rain,
    required this.snowfall,
    required this.windSpeed,
    required this.windDirection,
  });
  final DateTime time;
  final int code;
  final double temperature;
  final int precipitationProbability;
  final double rain;
  final double snowfall;
  final double windSpeed;
  final int windDirection;
}

/// 使用短连接超时和响应校验，网络失败交给调用方展示重试入口。
abstract final class WeatherService {
  /// 按城市名搜索最多五个候选项，用户选择后才请求天气坐标。
  static Future<List<WeatherPlace>> search(String query) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final Uri uri = Uri.https('geocoding-api.open-meteo.com', '/v1/search', {
        'name': query.trim(),
        'count': '5',
        'language': 'zh',
        'format': 'json',
      });
      final HttpClientRequest request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode != 200) throw const HttpException('城市搜索服务暂不可用');
      final Map<String, dynamic> body = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      final List<dynamic> results =
          body['results'] as List<dynamic>? ?? const [];
      return results
          .map((dynamic item) {
            final Map<String, dynamic> place = item as Map<String, dynamic>;
            return WeatherPlace(
              name: place['name'] as String,
              latitude: (place['latitude'] as num).toDouble(),
              longitude: (place['longitude'] as num).toDouble(),
              region:
                  (place['admin1'] as String?) ??
                  (place['country'] as String? ?? ''),
            );
          })
          .toList(growable: false);
    } finally {
      // 每次请求独立关闭连接，避免网络服务闲置连接常驻。
      client.close(force: true);
    }
  }

  /// 拉取八天逐日预报；调用方只在选中日期落入返回范围时展示数据。
  static Future<List<WeatherDay>> forecast(WeatherPlace place) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final Uri uri = Uri.https('api.open-meteo.com', '/v1/forecast', {
        'latitude': '${place.latitude}',
        'longitude': '${place.longitude}',
        'daily': 'weather_code,temperature_2m_min,temperature_2m_max',
        'timezone': 'auto',
        'forecast_days': '8',
      });
      final HttpClientRequest request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode != 200) throw const HttpException('天气服务暂不可用');
      final Map<String, dynamic> body = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      final Map<String, dynamic> daily = body['daily'] as Map<String, dynamic>;
      final List<dynamic> dates = daily['time'] as List<dynamic>;
      final List<dynamic> codes = daily['weather_code'] as List<dynamic>;
      final List<dynamic> lows = daily['temperature_2m_min'] as List<dynamic>;
      final List<dynamic> highs = daily['temperature_2m_max'] as List<dynamic>;
      return List<WeatherDay>.generate(
        dates.length,
        (int i) => WeatherDay(
          date: DateTime.parse(dates[i] as String),
          code: (codes[i] as num).toInt(),
          minimum: (lows[i] as num).toDouble(),
          maximum: (highs[i] as num).toDouble(),
        ),
        growable: false,
      );
    } finally {
      // 预报只在用户进入日历时请求，不启动后台轮询。
      client.close(force: true);
    }
  }

  /// 拉取八天逐小时天气，满足展开详情中的天气、雨雪和风况信息。
  static Future<List<WeatherHour>> hourly(WeatherPlace place) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final Uri uri = Uri.https('api.open-meteo.com', '/v1/forecast', {
        'latitude': '${place.latitude}', 'longitude': '${place.longitude}',
        'hourly': 'weather_code,temperature_2m,precipitation_probability,rain,snowfall,wind_speed_10m,wind_direction_10m',
        'timezone': 'auto', 'forecast_days': '8',
      });
      final HttpClientRequest request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      // 非成功响应不解析空结构，让页面明确进入天气不可用状态。
      if (response.statusCode != 200) throw const HttpException('逐小时天气暂不可用');
      final Map<String, dynamic> body = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      final Map<String, dynamic> hourly = body['hourly'] as Map<String, dynamic>;
      final List<dynamic> times = hourly['time'] as List<dynamic>;
      final List<dynamic> codes = hourly['weather_code'] as List<dynamic>;
      final List<dynamic> temperatures = hourly['temperature_2m'] as List<dynamic>;
      final List<dynamic> probabilities = hourly['precipitation_probability'] as List<dynamic>;
      final List<dynamic> rain = hourly['rain'] as List<dynamic>;
      final List<dynamic> snow = hourly['snowfall'] as List<dynamic>;
      final List<dynamic> speeds = hourly['wind_speed_10m'] as List<dynamic>;
      final List<dynamic> directions = hourly['wind_direction_10m'] as List<dynamic>;
      // 服务按同一小时索引并列返回各指标，因此直接组成不可变长度快照。
      return List<WeatherHour>.generate(
        times.length,
        (int i) => WeatherHour(
          time: DateTime.parse(times[i] as String),
          code: (codes[i] as num).toInt(),
          temperature: (temperatures[i] as num).toDouble(),
          precipitationProbability: (probabilities[i] as num).toInt(),
          rain: (rain[i] as num).toDouble(),
          snowfall: (snow[i] as num).toDouble(),
          windSpeed: (speeds[i] as num).toDouble(),
          windDirection: (directions[i] as num).toInt(),
        ),
        growable: false,
      );
    } finally {
      // 单次请求结束即释放连接，避免日历页面长期持有网络资源。
      client.close(force: true);
    }
  }
}

/// 将 WMO 天气代码换成简短中文，未知值保留为可辨认的无描述状态。
String weatherDescription(int code) {
  if (code == 0) return '晴';
  if (code <= 3) return '多云';
  if (code == 45 || code == 48) return '雾';
  if (code >= 51 && code <= 67) return '降雨';
  if (code >= 71 && code <= 77) return '降雪';
  if (code >= 80 && code <= 82) return '阵雨';
  if (code >= 85 && code <= 86) return '阵雪';
  if (code >= 95) return '雷雨';
  return '天气情况未知';
}
