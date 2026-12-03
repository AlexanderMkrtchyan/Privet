import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// Temperature display unit (device-local preference).
enum WeatherUnit {
  celsius,
  fahrenheit;

  String get storage => name;

  String get symbol => this == WeatherUnit.celsius ? 'C' : 'F';

  String get degreeLabel => this == WeatherUnit.celsius ? '°C' : '°F';

  String get settingsLabel =>
      this == WeatherUnit.celsius ? 'Celsius °C' : 'Fahrenheit °F';

  static WeatherUnit fromStorage(String? raw) {
    if (raw == 'fahrenheit') return WeatherUnit.fahrenheit;
    return WeatherUnit.celsius;
  }
}

/// Wind speed display unit (API values are km/h).
enum WeatherWindUnit {
  kmh,
  ms,
  mph,
  knots;

  String get storage => name;

  String get suffix => switch (this) {
        WeatherWindUnit.kmh => 'km/h',
        WeatherWindUnit.ms => 'm/s',
        WeatherWindUnit.mph => 'mph',
        WeatherWindUnit.knots => 'kn',
      };

  String get settingsLabel => switch (this) {
        WeatherWindUnit.kmh => 'km/h',
        WeatherWindUnit.ms => 'm/s',
        WeatherWindUnit.mph => 'mph',
        WeatherWindUnit.knots => 'Knots',
      };

  static WeatherWindUnit fromStorage(String? raw) {
    return switch (raw) {
      'ms' => WeatherWindUnit.ms,
      'mph' => WeatherWindUnit.mph,
      'knots' => WeatherWindUnit.knots,
      _ => WeatherWindUnit.kmh,
    };
  }
}

/// Atmospheric pressure display unit (API values are hPa / mbar).
enum WeatherPressureUnit {
  hpa,
  mmHg,
  inHg;

  String get storage => name;

  String get suffix => switch (this) {
        WeatherPressureUnit.hpa => 'hPa',
        WeatherPressureUnit.mmHg => 'mmHg',
        WeatherPressureUnit.inHg => 'inHg',
      };

  String get settingsLabel => switch (this) {
        WeatherPressureUnit.hpa => 'hPa / mbar',
        WeatherPressureUnit.mmHg => 'mmHg',
        WeatherPressureUnit.inHg => 'inHg',
      };

  static WeatherPressureUnit fromStorage(String? raw) {
    return switch (raw) {
      'mmHg' => WeatherPressureUnit.mmHg,
      'inHg' => WeatherPressureUnit.inHg,
      _ => WeatherPressureUnit.hpa,
    };
  }
}

/// Precipitation depth display unit (API values are mm ≈ L/m²).
enum WeatherPrecipUnit {
  mm,
  inch;

  String get storage => name;

  String get suffix => this == WeatherPrecipUnit.mm ? 'mm' : 'in';

  String get settingsLabel =>
      this == WeatherPrecipUnit.mm ? 'mm (L/m²)' : 'Inches';

  static WeatherPrecipUnit fromStorage(String? raw) {
    if (raw == 'inch') return WeatherPrecipUnit.inch;
    return WeatherPrecipUnit.mm;
  }
}

/// Resolved place used for the forecast (IP geo or manual search).
class WeatherPlace {
  const WeatherPlace({
    required this.name,
    required this.latitude,
    required this.longitude,
    this.country,
    this.fromIp = false,
  });

  final String name;
  final double latitude;
  final double longitude;
  final String? country;
  final bool fromIp;

  String get label {
    final c = country?.trim();
    if (c == null || c.isEmpty || c == name) return name;
    return '$name, $c';
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'latitude': latitude,
        'longitude': longitude,
        if (country != null) 'country': country,
        'fromIp': fromIp,
      };

  static WeatherPlace? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final name = (json['name'] as String?)?.trim() ?? '';
    final lat = (json['latitude'] as num?)?.toDouble();
    final lon = (json['longitude'] as num?)?.toDouble();
    if (name.isEmpty || lat == null || lon == null) return null;
    return WeatherPlace(
      name: name,
      latitude: lat,
      longitude: lon,
      country: (json['country'] as String?)?.trim(),
      fromIp: json['fromIp'] == true,
    );
  }
}

String _formatOneDecimal(double value) {
  final rounded = (value * 10).roundToDouble() / 10;
  return rounded == rounded.truncateToDouble()
      ? rounded.toStringAsFixed(0)
      : rounded.toStringAsFixed(1);
}

/// Format °C → display string in [unit] with one decimal when needed.
String formatTempC(double celsius, WeatherUnit unit) {
  final value = unit == WeatherUnit.celsius
      ? celsius
      : celsius * 9 / 5 + 32;
  return '${_formatOneDecimal(value)}°';
}

/// Format wind stored as km/h into [unit].
String formatWindKmh(double kmh, WeatherWindUnit unit) {
  final value = switch (unit) {
    WeatherWindUnit.kmh => kmh,
    WeatherWindUnit.ms => kmh / 3.6,
    WeatherWindUnit.mph => kmh * 0.621371,
    WeatherWindUnit.knots => kmh / 1.852,
  };
  return '${_formatOneDecimal(value)} ${unit.suffix}';
}

/// Format pressure stored as hPa into [unit].
String formatPressureHpa(double hpa, WeatherPressureUnit unit) {
  switch (unit) {
    case WeatherPressureUnit.hpa:
      return '${hpa.round()} ${unit.suffix}';
    case WeatherPressureUnit.mmHg:
      return '${(hpa * 0.750062).round()} ${unit.suffix}';
    case WeatherPressureUnit.inHg:
      return '${(hpa * 0.02953).toStringAsFixed(2)} ${unit.suffix}';
  }
}

/// Format precipitation depth stored as mm (≈ L/m²) into [unit].
String formatPrecipMm(double mm, WeatherPrecipUnit unit) {
  if (unit == WeatherPrecipUnit.mm) {
    return '${_formatOneDecimal(mm)} ${unit.suffix}';
  }
  return '${(mm / 25.4).toStringAsFixed(2)} ${unit.suffix}';
}

/// Format snowfall stored as cm into precip [unit].
String formatSnowCm(double cm, WeatherPrecipUnit unit) {
  if (unit == WeatherPrecipUnit.mm) {
    return '${_formatOneDecimal(cm)} cm';
  }
  return '${(cm / 2.54).toStringAsFixed(2)} in';
}

String windCompass(double degrees) {
  const labels = [
    'N',
    'NNE',
    'NE',
    'ENE',
    'E',
    'ESE',
    'SE',
    'SSE',
    'S',
    'SSW',
    'SW',
    'WSW',
    'W',
    'WNW',
    'NW',
    'NNW',
  ];
  final i = ((degrees % 360) / 22.5).round() % 16;
  return labels[i];
}

/// Current conditions snapshot for the inbox chip.
class WeatherSnapshot {
  const WeatherSnapshot({
    required this.place,
    required this.temperatureC,
    required this.apparentC,
    required this.weatherCode,
    required this.isDay,
    required this.fetchedAt,
  });

  final WeatherPlace place;
  final double temperatureC;
  final double apparentC;
  final int weatherCode;
  final bool isDay;
  final DateTime fetchedAt;

  double temperatureIn(WeatherUnit unit) {
    final value = unit == WeatherUnit.celsius
        ? temperatureC
        : temperatureC * 9 / 5 + 32;
    return (value * 10).roundToDouble() / 10;
  }

  String displayTemp(WeatherUnit unit) => formatTempC(temperatureC, unit);

  String displayApparent(WeatherUnit unit) => formatTempC(apparentC, unit);

  WeatherCondition get condition =>
      WeatherCondition.fromCode(weatherCode, isDay);
}

class WeatherHourPoint {
  const WeatherHourPoint({
    required this.time,
    required this.temperatureC,
    required this.precipProbability,
    required this.weatherCode,
  });

  final DateTime time;
  final double temperatureC;
  final int precipProbability;
  final int weatherCode;

  WeatherCondition condition({required bool isDay}) =>
      WeatherCondition.fromCode(weatherCode, isDay);
}

class WeatherDayPoint {
  const WeatherDayPoint({
    required this.date,
    required this.weatherCode,
    required this.tempMaxC,
    required this.tempMinC,
    required this.sunrise,
    required this.sunset,
    required this.precipSumMm,
    required this.precipProbabilityMax,
    required this.windMaxKmh,
  });

  final DateTime date;
  final int weatherCode;
  final double tempMaxC;
  final double tempMinC;
  final DateTime sunrise;
  final DateTime sunset;
  final double precipSumMm;
  final int precipProbabilityMax;
  final double windMaxKmh;

  WeatherCondition get condition =>
      WeatherCondition.fromCode(weatherCode, true);
}

/// Current air-quality sample from IQAir (via Privet `/weather/air-quality`).
class WeatherAirQuality {
  const WeatherAirQuality({
    required this.usAqi,
    required this.mapUrl,
    this.pm25,
    this.city,
    this.state,
    this.country,
    this.mainPollutant,
  });

  final int usAqi;
  final double? pm25;
  final String? city;
  final String? state;
  final String? country;
  final String? mainPollutant;
  final String mapUrl;

  /// US EPA AQI band label.
  String get usLabel {
    final v = usAqi;
    if (v <= 50) return 'Good';
    if (v <= 100) return 'Moderate';
    if (v <= 150) return 'Sensitive';
    if (v <= 200) return 'Unhealthy';
    if (v <= 300) return 'Very unhealthy';
    return 'Hazardous';
  }

  /// Compact tile value, e.g. `81 Moderate`.
  String get displayUs => '$usAqi $usLabel';

  String? get displayPm25 {
    final v = pm25;
    if (v == null) return null;
    final text = v >= 10 ? v.round().toString() : v.toStringAsFixed(1);
    return '$text µg/m³';
  }

  /// Soft tint for the AQI value (US EPA bands).
  Color get usColor {
    final v = usAqi;
    if (v <= 50) return const Color(0xFF50C878);
    if (v <= 100) return const Color(0xFFE8C547);
    if (v <= 150) return const Color(0xFFE8923A);
    if (v <= 200) return const Color(0xFFE24B4B);
    if (v <= 300) return const Color(0xFF9B59B6);
    return const Color(0xFF7E0023);
  }

  static WeatherAirQuality? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final aqius = (json['aqius'] as num?)?.toInt();
    if (aqius == null) return null;
    final mapUrl = (json['mapUrl'] as String?)?.trim();
    return WeatherAirQuality(
      usAqi: aqius,
      pm25: (json['pm25'] as num?)?.toDouble(),
      city: (json['city'] as String?)?.trim(),
      state: (json['state'] as String?)?.trim(),
      country: (json['country'] as String?)?.trim(),
      mainPollutant: (json['mainPollutant'] as String?)?.trim(),
      mapUrl: (mapUrl != null && mapUrl.isNotEmpty)
          ? mapUrl
          : 'https://www.iqair.com/earth',
    );
  }
}

/// Full week forecast for the large panel.
class WeatherForecast {
  const WeatherForecast({
    required this.place,
    required this.temperatureC,
    required this.apparentC,
    required this.weatherCode,
    required this.isDay,
    required this.humidity,
    required this.cloudCover,
    required this.pressureHpa,
    required this.windSpeedKmh,
    required this.windDirectionDeg,
    required this.windGustsKmh,
    required this.precipitationMm,
    required this.rainMm,
    required this.snowfallCm,
    required this.timezone,
    required this.elevationM,
    required this.hourly,
    required this.daily,
    required this.fetchedAt,
    this.airQuality,
  });

  final WeatherPlace place;
  final double temperatureC;
  final double apparentC;
  final int weatherCode;
  final bool isDay;
  final int humidity;
  final int cloudCover;
  final double pressureHpa;
  final double windSpeedKmh;
  final double windDirectionDeg;
  final double windGustsKmh;
  final double precipitationMm;
  final double rainMm;
  final double snowfallCm;
  final String timezone;
  final double? elevationM;
  final List<WeatherHourPoint> hourly;
  final List<WeatherDayPoint> daily;
  final DateTime fetchedAt;
  final WeatherAirQuality? airQuality;

  WeatherCondition get condition =>
      WeatherCondition.fromCode(weatherCode, isDay);

  WeatherDayPoint? get today => daily.isEmpty ? null : daily.first;

  DateTime? get sunrise => today?.sunrise;
  DateTime? get sunset => today?.sunset;

  /// 0…1 progress of the sun along today's arc. Null when sunrise/sunset missing.
  /// Outside daylight clamps to 0 (pre-dawn) or 1 (after dusk).
  double? get sunProgress {
    final rise = sunrise;
    final set = sunset;
    if (rise == null || set == null) return null;
    final span = set.difference(rise).inSeconds;
    if (span <= 0) return null;
    final now = DateTime.now();
    final elapsed = now.difference(rise).inSeconds;
    if (elapsed <= 0) return 0;
    if (elapsed >= span) return 1;
    return elapsed / span;
  }

  bool get isDaylight {
    final rise = sunrise;
    final set = sunset;
    if (rise == null || set == null) return isDay;
    final now = DateTime.now();
    return !now.isBefore(rise) && !now.isAfter(set);
  }

  WeatherSnapshot get asSnapshot => WeatherSnapshot(
        place: place,
        temperatureC: temperatureC,
        apparentC: apparentC,
        weatherCode: weatherCode,
        isDay: isDay,
        fetchedAt: fetchedAt,
      );

  /// Upcoming hours from "now" (local), capped.
  List<WeatherHourPoint> upcomingHours({int count = 24}) {
    final now = DateTime.now();
    final start = hourly.indexWhere(
      (h) => !h.time.isBefore(now.subtract(const Duration(minutes: 30))),
    );
    final from = start < 0 ? 0 : start;
    return hourly.skip(from).take(count).toList(growable: false);
  }

  /// All hourly points that fall on the calendar [day] (local date).
  List<WeatherHourPoint> hoursForDay(DateTime day) {
    return hourly
        .where(
          (h) =>
              h.time.year == day.year &&
              h.time.month == day.month &&
              h.time.day == day.day,
        )
        .toList(growable: false);
  }

  static bool isSameCalendarDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}

/// Animated weather layer under the day arc (above the boxing stick figure).
enum WeatherFxKind {
  clear,
  cloudy,
  overcast,
  drizzle,
  rain,
  showers,
  snow,
  hail,
  fog,
  smog,
  thunder;

  String get label => switch (this) {
        WeatherFxKind.clear => 'Clear',
        WeatherFxKind.cloudy => 'Clouds',
        WeatherFxKind.overcast => 'Overcast',
        WeatherFxKind.drizzle => 'Drizzle',
        WeatherFxKind.rain => 'Rain',
        WeatherFxKind.showers => 'Showers',
        WeatherFxKind.snow => 'Snow',
        WeatherFxKind.hail => 'Hail',
        WeatherFxKind.fog => 'Fog',
        WeatherFxKind.smog => 'Smog',
        WeatherFxKind.thunder => 'Thunder',
      };

  IconData get icon => switch (this) {
        WeatherFxKind.clear => Icons.wb_sunny_rounded,
        WeatherFxKind.cloudy => Icons.cloud_rounded,
        WeatherFxKind.overcast => Icons.cloud_queue_rounded,
        WeatherFxKind.drizzle => Icons.grain_rounded,
        WeatherFxKind.rain => Icons.umbrella_rounded,
        WeatherFxKind.showers => Icons.beach_access_rounded,
        WeatherFxKind.snow => Icons.ac_unit_rounded,
        WeatherFxKind.hail => Icons.severe_cold_rounded,
        WeatherFxKind.fog => Icons.foggy,
        WeatherFxKind.smog => Icons.blur_on_rounded,
        WeatherFxKind.thunder => Icons.thunderstorm_rounded,
      };

  static WeatherFxKind fromCode(int code) {
    switch (code) {
      case 0:
      case 1:
        return WeatherFxKind.clear;
      case 2:
        return WeatherFxKind.cloudy;
      case 3:
        return WeatherFxKind.overcast;
      case 45:
        return WeatherFxKind.fog;
      case 48:
        return WeatherFxKind.smog;
      case 51:
      case 53:
      case 55:
      case 56:
      case 57:
        return WeatherFxKind.drizzle;
      case 61:
      case 63:
      case 65:
      case 66:
      case 67:
        return WeatherFxKind.rain;
      case 71:
      case 73:
      case 75:
      case 77:
      case 85:
      case 86:
        return WeatherFxKind.snow;
      case 80:
      case 81:
      case 82:
        return WeatherFxKind.showers;
      case 96:
      case 99:
        return WeatherFxKind.hail;
      case 95:
        return WeatherFxKind.thunder;
      default:
        return WeatherFxKind.cloudy;
    }
  }
}

/// WMO weather interpretation code → icon + short label (WeaWow-style chip).
class WeatherCondition {
  const WeatherCondition({
    required this.label,
    required this.icon,
    required this.fx,
  });

  final String label;
  final IconData icon;
  final WeatherFxKind fx;

  static WeatherCondition fromCode(int code, bool isDay) {
    final fx = WeatherFxKind.fromCode(code);
    switch (code) {
      case 0:
        return WeatherCondition(
          label: 'Clear',
          icon: isDay ? Icons.wb_sunny_rounded : Icons.nights_stay_rounded,
          fx: fx,
        );
      case 1:
        return WeatherCondition(
          label: 'Mostly clear',
          icon: isDay ? Icons.wb_sunny_rounded : Icons.nights_stay_rounded,
          fx: fx,
        );
      case 2:
        return WeatherCondition(
          label: 'Partly cloudy',
          icon: Icons.cloud_rounded,
          fx: fx,
        );
      case 3:
        return const WeatherCondition(
          label: 'Overcast',
          icon: Icons.cloud_rounded,
          fx: WeatherFxKind.overcast,
        );
      case 45:
        return const WeatherCondition(
          label: 'Fog',
          icon: Icons.foggy,
          fx: WeatherFxKind.fog,
        );
      case 48:
        return const WeatherCondition(
          label: 'Fog',
          icon: Icons.foggy,
          fx: WeatherFxKind.smog,
        );
      case 51:
      case 53:
      case 55:
      case 56:
      case 57:
        return const WeatherCondition(
          label: 'Drizzle',
          icon: Icons.grain_rounded,
          fx: WeatherFxKind.drizzle,
        );
      case 61:
      case 63:
      case 65:
      case 66:
      case 67:
        return const WeatherCondition(
          label: 'Rain',
          icon: Icons.umbrella_rounded,
          fx: WeatherFxKind.rain,
        );
      case 71:
      case 73:
      case 75:
      case 77:
        return const WeatherCondition(
          label: 'Snow',
          icon: Icons.ac_unit_rounded,
          fx: WeatherFxKind.snow,
        );
      case 80:
      case 81:
      case 82:
        return const WeatherCondition(
          label: 'Showers',
          icon: Icons.beach_access_rounded,
          fx: WeatherFxKind.showers,
        );
      case 85:
      case 86:
        return const WeatherCondition(
          label: 'Snow showers',
          icon: Icons.cloudy_snowing,
          fx: WeatherFxKind.snow,
        );
      case 95:
        return const WeatherCondition(
          label: 'Thunderstorm',
          icon: Icons.thunderstorm_rounded,
          fx: WeatherFxKind.thunder,
        );
      case 96:
      case 99:
        return const WeatherCondition(
          label: 'Thunderstorm',
          icon: Icons.thunderstorm_rounded,
          fx: WeatherFxKind.hail,
        );
      default:
        return WeatherCondition(
          label: 'Weather',
          icon: Icons.cloud_queue_rounded,
          fx: fx,
        );
    }
  }
}

/// Open-Meteo + IP geolocation (ipwho.is). No API key.
class WeatherService {
  WeatherService._();

  static const _geoUrl = 'https://ipwho.is/';
  static const _forecastHost = 'api.open-meteo.com';
  static const _geocodeHost = 'geocoding-api.open-meteo.com';

  /// Used when IP geo is rate-limited / unreachable so the panel still works.
  static const fallbackPlace = WeatherPlace(
    name: 'Yerevan',
    latitude: 40.1792,
    longitude: 44.4991,
    country: 'Armenia',
    fromIp: true,
  );

  static Future<WeatherPlace> resolveIpPlace() async {
    try {
      final res = await http
          .get(Uri.parse(_geoUrl))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return fallbackPlace;
      }
      final json = jsonDecode(res.body);
      if (json is! Map<String, dynamic> || json['success'] != true) {
        return fallbackPlace;
      }
      final lat = (json['latitude'] as num?)?.toDouble();
      final lon = (json['longitude'] as num?)?.toDouble();
      final city = (json['city'] as String?)?.trim();
      final region = (json['region'] as String?)?.trim();
      final country = (json['country'] as String?)?.trim();
      if (lat == null || lon == null) return fallbackPlace;
      final name = (city != null && city.isNotEmpty)
          ? city
          : (region != null && region.isNotEmpty)
              ? region
              : (country != null && country.isNotEmpty)
                  ? country
                  : 'My location';
      return WeatherPlace(
        name: name,
        latitude: lat,
        longitude: lon,
        country: country,
        fromIp: true,
      );
    } catch (_) {
      return fallbackPlace;
    }
  }

  static Future<List<WeatherPlace>> searchPlaces(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final uri = Uri.https(_geocodeHost, '/v1/search', {
      'name': q,
      'count': '6',
      'language': 'en',
      'format': 'json',
    });
    final res = await http.get(uri).timeout(const Duration(seconds: 8));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Location search failed (${res.statusCode})');
    }
    final json = jsonDecode(res.body);
    if (json is! Map<String, dynamic>) return const [];
    final rows = json['results'];
    if (rows is! List) return const [];
    final out = <WeatherPlace>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final name = (row['name'] as String?)?.trim() ?? '';
      final lat = (row['latitude'] as num?)?.toDouble();
      final lon = (row['longitude'] as num?)?.toDouble();
      if (name.isEmpty || lat == null || lon == null) continue;
      final admin = (row['admin1'] as String?)?.trim();
      final country = (row['country'] as String?)?.trim();
      final label = admin != null && admin.isNotEmpty && admin != name
          ? '$name, $admin'
          : name;
      out.add(
        WeatherPlace(
          name: label,
          latitude: lat,
          longitude: lon,
          country: country,
        ),
      );
    }
    return out;
  }

  static WeatherPlace? decodePlace(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) return WeatherPlace.fromJson(json);
      if (json is Map) {
        return WeatherPlace.fromJson(Map<String, dynamic>.from(json));
      }
    } catch (_) {}
    return null;
  }

  static Future<WeatherSnapshot> fetchCurrent(WeatherPlace place) async {
    final forecast = await fetchForecast(place);
    return forecast.asSnapshot;
  }

  /// [airQuality] is usually Privet `/weather/air-quality` (IQAir). Best-effort.
  static Future<WeatherForecast> fetchForecast(
    WeatherPlace place, {
    Future<WeatherAirQuality?> Function(WeatherPlace place)? airQuality,
  }) async {
    final forecastFuture = _fetchForecastJson(place);
    final airFuture = airQuality?.call(place);
    final json = await forecastFuture;
    WeatherAirQuality? air;
    if (airFuture != null) {
      try {
        air = await airFuture;
      } catch (_) {
        air = null;
      }
    }

    final current = json['current'];
    if (current is! Map) {
      throw StateError('Weather missing current conditions');
    }
    final temp = (current['temperature_2m'] as num?)?.toDouble();
    if (temp == null) throw StateError('Weather missing temperature');

    final hourly = <WeatherHourPoint>[];
    final h = json['hourly'];
    if (h is Map) {
      final times = h['time'];
      final temps = h['temperature_2m'];
      final probs = h['precipitation_probability'];
      final codes = h['weather_code'];
      if (times is List) {
        for (var i = 0; i < times.length; i++) {
          final raw = times[i]?.toString();
          if (raw == null) continue;
          final t = DateTime.tryParse(raw);
          if (t == null) continue;
          hourly.add(
            WeatherHourPoint(
              time: t,
              temperatureC: (temps is List && i < temps.length)
                  ? (temps[i] as num?)?.toDouble() ?? 0
                  : 0,
              precipProbability: (probs is List && i < probs.length)
                  ? (probs[i] as num?)?.toInt() ?? 0
                  : 0,
              weatherCode: (codes is List && i < codes.length)
                  ? (codes[i] as num?)?.toInt() ?? 0
                  : 0,
            ),
          );
        }
      }
    }

    final daily = <WeatherDayPoint>[];
    final d = json['daily'];
    if (d is Map) {
      final times = d['time'];
      final codes = d['weather_code'];
      final maxes = d['temperature_2m_max'];
      final mins = d['temperature_2m_min'];
      final rises = d['sunrise'];
      final sets = d['sunset'];
      final precip = d['precipitation_sum'];
      final precipProb = d['precipitation_probability_max'];
      final wind = d['wind_speed_10m_max'];
      if (times is List) {
        for (var i = 0; i < times.length; i++) {
          final raw = times[i]?.toString();
          if (raw == null) continue;
          final date = DateTime.tryParse(raw);
          final rise = rises is List && i < rises.length
              ? DateTime.tryParse(rises[i]?.toString() ?? '')
              : null;
          final set = sets is List && i < sets.length
              ? DateTime.tryParse(sets[i]?.toString() ?? '')
              : null;
          if (date == null || rise == null || set == null) continue;
          daily.add(
            WeatherDayPoint(
              date: date,
              weatherCode: (codes is List && i < codes.length)
                  ? (codes[i] as num?)?.toInt() ?? 0
                  : 0,
              tempMaxC: (maxes is List && i < maxes.length)
                  ? (maxes[i] as num?)?.toDouble() ?? 0
                  : 0,
              tempMinC: (mins is List && i < mins.length)
                  ? (mins[i] as num?)?.toDouble() ?? 0
                  : 0,
              sunrise: rise,
              sunset: set,
              precipSumMm: (precip is List && i < precip.length)
                  ? (precip[i] as num?)?.toDouble() ?? 0
                  : 0,
              precipProbabilityMax:
                  (precipProb is List && i < precipProb.length)
                      ? (precipProb[i] as num?)?.toInt() ?? 0
                      : 0,
              windMaxKmh: (wind is List && i < wind.length)
                  ? (wind[i] as num?)?.toDouble() ?? 0
                  : 0,
            ),
          );
        }
      }
    }

    return WeatherForecast(
      place: place,
      temperatureC: temp,
      apparentC: (current['apparent_temperature'] as num?)?.toDouble() ?? temp,
      weatherCode: (current['weather_code'] as num?)?.toInt() ?? 0,
      isDay: current['is_day'] == 1 || current['is_day'] == true,
      humidity: (current['relative_humidity_2m'] as num?)?.toInt() ?? 0,
      cloudCover: (current['cloud_cover'] as num?)?.toInt() ?? 0,
      pressureHpa: (current['pressure_msl'] as num?)?.toDouble() ?? 0,
      windSpeedKmh: (current['wind_speed_10m'] as num?)?.toDouble() ?? 0,
      windDirectionDeg:
          (current['wind_direction_10m'] as num?)?.toDouble() ?? 0,
      windGustsKmh: (current['wind_gusts_10m'] as num?)?.toDouble() ?? 0,
      precipitationMm: (current['precipitation'] as num?)?.toDouble() ?? 0,
      rainMm: (current['rain'] as num?)?.toDouble() ?? 0,
      snowfallCm: (current['snowfall'] as num?)?.toDouble() ?? 0,
      timezone: (json['timezone'] as String?) ?? 'local',
      elevationM: (json['elevation'] as num?)?.toDouble(),
      hourly: hourly,
      daily: daily,
      fetchedAt: DateTime.now(),
      airQuality: air,
    );
  }

  static Future<Map<String, dynamic>> _fetchForecastJson(
    WeatherPlace place,
  ) async {
    final uri = Uri.https(_forecastHost, '/v1/forecast', {
      'latitude': place.latitude.toString(),
      'longitude': place.longitude.toString(),
      'current': [
        'temperature_2m',
        'relative_humidity_2m',
        'apparent_temperature',
        'is_day',
        'precipitation',
        'rain',
        'snowfall',
        'weather_code',
        'cloud_cover',
        'pressure_msl',
        'wind_speed_10m',
        'wind_direction_10m',
        'wind_gusts_10m',
      ].join(','),
      'hourly': 'temperature_2m,precipitation_probability,weather_code',
      'daily': [
        'weather_code',
        'temperature_2m_max',
        'temperature_2m_min',
        'sunrise',
        'sunset',
        'precipitation_sum',
        'precipitation_probability_max',
        'wind_speed_10m_max',
      ].join(','),
      'timezone': 'auto',
      'forecast_days': '7',
    });
    final res = await http.get(uri).timeout(const Duration(seconds: 12));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Weather fetch failed (${res.statusCode})');
    }
    final json = jsonDecode(res.body);
    if (json is! Map<String, dynamic>) {
      throw StateError('Weather response invalid');
    }
    return json;
  }

}
