import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state.dart';
import '../theme.dart';
import '../util/privet_sheet.dart';
import '../util/weather.dart';
import 'home_news_dock.dart';
import 'weather_day_arc.dart';

/// What the hourly graph plots — toggled by the stats boxes above it.
enum _HourlyGraphMetric { temperature, precipChance }

/// Opens the full-week weather panel. Returns true when place/unit changed.
Future<bool?> showWeatherPanel(
  BuildContext context, {
  required PrivetState state,
}) {
  return showPrivetSheet<bool>(
    context: context,
    backgroundColor: PrivetTheme.panel,
    isScrollControlled: true,
    showDragHandle: true,
    desktopMaxWidth: 560,
    desktopMaxHeightFraction: 0.92,
    builder: (ctx) => WeatherPanel(state: state),
  );
}

class WeatherPanel extends StatefulWidget {
  const WeatherPanel({
    super.key,
    required this.state,
    this.embedded = false,
  });

  final PrivetState state;

  /// Full-pane home (desktop empty chat): no close, graph open, week side rail.
  final bool embedded;

  @override
  State<WeatherPanel> createState() => _WeatherPanelState();
}

class _WeatherPanelState extends State<WeatherPanel> {
  WeatherForecast? _forecast;
  String? _error;
  bool _loading = true;
  bool _changed = false;
  bool _busy = false;
  int _selectedDayIndex = 0;
  /// Null = hourly graph closed; click a stats box to open, again to close.
  _HourlyGraphMetric? _graphMetric;
  bool _settingsOpen = false;

  /// Desktop news dock height. Null = default (flush under metrics).
  double? _newsHeight;

  final _bodyScroll = ScrollController();
  final _locationCtrl = TextEditingController();
  List<WeatherPlace> _hits = const [];
  bool _searching = false;
  Timer? _debounce;

  static const double _desktopSceneH = 188;
  static const double _newsHandleH = 10;
  static const double _newsMinH = 210;
  static const double _newsTwoRowH = 320;

  /// Settings gear + day/night arc (scene + timeline) — news max stops here.
  double get _newsTopMin =>
      56 + (_desktopSceneH + 28) + 30 + 2; // gear + stage + timeline + pad

  /// Full hero (arc + big temp) + metrics strip under it.
  double get _newsDefaultTop =>
      _newsTopMin + 81 + 8 + 60; // temp row + pad + metrics

  void _toggleGraphMetric(_HourlyGraphMetric metric) {
    setState(() {
      _graphMetric = _graphMetric == metric ? null : metric;
    });
  }

  @override
  void initState() {
    super.initState();
    // Open on precip chance — weather body scrolls above the news dock.
    _graphMetric = _HourlyGraphMetric.precipChance;
    final place = widget.state.weatherPlace;
    if (place != null && !place.fromIp) {
      _locationCtrl.text = place.name;
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _bodyScroll.dispose();
    _locationCtrl.dispose();
    super.dispose();
  }

  void _selectDay(int index) {
    if (_selectedDayIndex != index) {
      setState(() => _selectedDayIndex = index);
    }
    // After the day content rebuilds, ease back to the hero at the top.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_bodyScroll.hasClients) return;
      unawaited(
        _bodyScroll.animateTo(
          0,
          duration: const Duration(milliseconds: 380),
          curve: Curves.easeOutCubic,
        ),
      );
    });
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      var place = widget.state.weatherPlace;
      if (place == null || place.fromIp) {
        place = await WeatherService.resolveIpPlace();
        await widget.state.setWeatherPlace(place);
      }
      final api = widget.state.api;
      final forecast = await WeatherService.fetchForecast(
        place,
        airQuality: (p) => api.airQuality(
          lat: p.latitude,
          lon: p.longitude,
        ),
      );
      if (!mounted) return;
      setState(() {
        _forecast = forecast;
        _selectedDayIndex = 0;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Bad state: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _pickPlace(WeatherPlace place) async {
    setState(() => _busy = true);
    try {
      await widget.state.setWeatherPlace(place);
      _changed = true;
      _locationCtrl.text = place.fromIp ? '' : place.name;
      setState(() {
        _hits = const [];
        _busy = false;
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  Future<void> _useIp() async {
    setState(() => _busy = true);
    try {
      final place = await WeatherService.resolveIpPlace();
      await widget.state.setWeatherPlace(place);
      _changed = true;
      _locationCtrl.clear();
      setState(() {
        _hits = const [];
        _busy = false;
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 280), () {
      unawaited(_search(value));
    });
  }

  Future<void> _search(String raw) async {
    final q = raw.trim();
    if (q.length < 2) {
      if (mounted) setState(() => _hits = const []);
      return;
    }
    setState(() => _searching = true);
    try {
      final hits = await WeatherService.searchPlaces(q);
      if (!mounted) return;
      setState(() {
        _hits = hits;
        _searching = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _hits = const [];
        _searching = false;
      });
    }
  }

  void _close() {
    if (widget.embedded) return;
    Navigator.of(context).pop(_changed ? true : null);
  }

  VoidCallback? get _closeAction => widget.embedded ? null : _close;

  @override
  Widget build(BuildContext context) {
    final unit = widget.state.weatherUnit;
    final windUnit = widget.state.weatherWindUnit;
    final pressureUnit = widget.state.weatherPressureUnit;
    final precipUnit = widget.state.weatherPrecipUnit;
    final forecast = _forecast;

    return LayoutBuilder(
      builder: (context, constraints) {
        final screenH = MediaQuery.sizeOf(context).height;
        final height = constraints.maxHeight.isFinite
            ? constraints.maxHeight
            : screenH * 0.92;
        return SizedBox(
          height: height,
          child: Focus(
            autofocus: !widget.embedded,
            onKeyEvent: (node, event) {
              if (widget.embedded) return KeyEventResult.ignored;
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                _close();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: Material(
              color: PrivetTheme.panel,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_settingsOpen)
                    _WeatherPanelChrome(
                      title: 'Settings',
                      showBack: true,
                      onBack: () => setState(() => _settingsOpen = false),
                      onClose: _closeAction,
                    ),
                  Expanded(
                    child: _settingsOpen
                        ? _WeatherUnitsSettings(
                            state: widget.state,
                            onChanged: () {
                              _changed = true;
                              setState(() {});
                            },
                            locationSection: _buildLocationSection(),
                          )
                        : _loading
                        ? Column(
                            children: [
                              _WeatherPanelChrome(
                                title: 'Weather',
                                onOpenSettings: () =>
                                    setState(() => _settingsOpen = true),
                                onClose: _closeAction,
                              ),
                              Expanded(
                                child: Center(
                                  child: CircularProgressIndicator(
                                    color: PrivetTheme.signal,
                                  ),
                                ),
                              ),
                            ],
                          )
                        : forecast == null
                            ? Column(
                                children: [
                                  _WeatherPanelChrome(
                                    title: 'Weather',
                                    onOpenSettings: () =>
                                        setState(() => _settingsOpen = true),
                                    onClose: _closeAction,
                                  ),
                                  Expanded(
                                    child: _ErrorBody(
                                      message:
                                          _error ?? 'Could not load weather',
                                      onRetry: _load,
                                    ),
                                  ),
                                ],
                              )
                            : _buildForecastBody(
                                forecast: forecast,
                                unit: unit,
                                windUnit: windUnit,
                                pressureUnit: pressureUnit,
                                precipUnit: precipUnit,
                              ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildForecastBody({
    required WeatherForecast forecast,
    required WeatherUnit unit,
    required WeatherWindUnit windUnit,
    required WeatherPressureUnit pressureUnit,
    required WeatherPrecipUnit precipUnit,
  }) {
    if (widget.embedded) {
      return _buildDesktopForecastBody(
        forecast: forecast,
        unit: unit,
        windUnit: windUnit,
        pressureUnit: pressureUnit,
        precipUnit: precipUnit,
      );
    }

    final dayIndex = _selectedDayIndex.clamp(0, forecast.daily.length - 1);
    final selectedDay =
        forecast.daily.isEmpty ? null : forecast.daily[dayIndex];
    final isToday = selectedDay != null &&
        WeatherForecast.isSameCalendarDay(selectedDay.date, DateTime.now());
    final now = DateTime.now();
    final daylight = isToday
        ? !now.isBefore(selectedDay.sunrise) &&
            !now.isAfter(selectedDay.sunset)
        : true;

    final hero = _WeatherSkyHero(
      daylight: daylight,
      summary: _WeatherHeroSummary(
        unit: unit,
        isToday: isToday,
        forecast: forecast,
        day: selectedDay,
      ),
      onOpenSettings: () => setState(() => _settingsOpen = true),
      onClose: _closeAction,
      child: WeatherDayArcCard(
        day: selectedDay,
        liveNow: isToday,
        flush: true,
        fxKind: isToday
            ? forecast.condition.fx
            : (selectedDay?.condition.fx ?? forecast.condition.fx),
        windSpeedKmh: isToday
            ? forecast.windSpeedKmh
            : (selectedDay?.windMaxKmh ?? forecast.windSpeedKmh),
        windDirectionDeg: forecast.windDirectionDeg,
        cloudCover: forecast.cloudCover,
      ),
    );

    final hours = selectedDay == null
        ? forecast.upcomingHours()
        : forecast.hoursForDay(selectedDay.date);
    final graphMetric = _graphMetric;

    final details = <Widget>[
      if (isToday)
        _StatsGrid(
          forecast: forecast,
          unit: unit,
          windUnit: windUnit,
          pressureUnit: pressureUnit,
          precipUnit: precipUnit,
          graphMetric: _graphMetric,
          onGraphMetric: _toggleGraphMetric,
        )
      else if (selectedDay != null)
        _DayStatsGrid(
          day: selectedDay,
          unit: unit,
          windUnit: windUnit,
          precipUnit: precipUnit,
          graphMetric: _graphMetric,
          onGraphMetric: _toggleGraphMetric,
        ),
      const SizedBox(height: 20),
      _SectionLabel(
        graphMetric == _HourlyGraphMetric.precipChance
            ? (isToday ? 'Precip chance by hour' : 'Precip chance')
            : (isToday ? 'Today by hour' : 'By hour'),
      ),
      const SizedBox(height: 10),
      AnimatedSize(
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: graphMetric == null
            ? const SizedBox(width: double.infinity)
            : Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: _HourlyGraph(
                  hours: hours,
                  unit: unit,
                  metric: graphMetric,
                  highlightNow: isToday,
                ),
              ),
      ),
      _HourlyStrip(
        hours: hours,
        unit: unit,
        metric: graphMetric ?? _HourlyGraphMetric.temperature,
        highlightNow: isToday,
      ),
      const SizedBox(height: 20),
      const _SectionLabel('This week'),
      const SizedBox(height: 10),
      _WeekList(
        forecast: forecast,
        unit: unit,
        selectedIndex: dayIndex,
        onSelect: _selectDay,
      ),
    ];

    return ListView(
      controller: _bodyScroll,
      padding: EdgeInsets.zero,
      children: [
        hero,
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: details,
          ),
        ),
      ],
    );
  }

  /// Desktop empty-chat home: sticky weather top, scrollable week, news dock.
  Widget _buildDesktopForecastBody({
    required WeatherForecast forecast,
    required WeatherUnit unit,
    required WeatherWindUnit windUnit,
    required WeatherPressureUnit pressureUnit,
    required WeatherPrecipUnit precipUnit,
  }) {
    final dayIndex = _selectedDayIndex.clamp(0, forecast.daily.length - 1);
    final selectedDay =
        forecast.daily.isEmpty ? null : forecast.daily[dayIndex];
    final isToday = selectedDay != null &&
        WeatherForecast.isSameCalendarDay(selectedDay.date, DateTime.now());
    final now = DateTime.now();
    final daylight = isToday
        ? !now.isBefore(selectedDay.sunrise) &&
            !now.isAfter(selectedDay.sunset)
        : true;
    final hours = selectedDay == null
        ? forecast.upcomingHours()
        : forecast.hoursForDay(selectedDay.date);
    final graphMetric = _graphMetric;

    final metrics = isToday
        ? _todayStatItems(
            forecast: forecast,
            unit: unit,
            windUnit: windUnit,
            pressureUnit: pressureUnit,
            precipUnit: precipUnit,
          )
        : selectedDay == null
            ? const <_StatItem>[]
            : _dayStatItems(
                day: selectedDay,
                unit: unit,
                windUnit: windUnit,
                precipUnit: precipUnit,
              );

    return LayoutBuilder(
      builder: (context, constraints) {
        final paneH = constraints.maxHeight;
        final maxNews = paneH - _newsTopMin - _newsHandleH;
        final showNews = maxNews >= _newsMinH;
        final defaultNews = (paneH - _newsDefaultTop - _newsHandleH)
            .clamp(_newsMinH, maxNews)
            .toDouble();
        final newsH = showNews
            ? (_newsHeight ?? defaultNews)
                .clamp(_newsMinH, maxNews)
                .toDouble()
            : 0.0;
        final twoNewsRows = newsH >= _newsTwoRowH;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Weather scrolls above the news dock.
            Expanded(
              child: ListView(
                controller: _bodyScroll,
                padding: EdgeInsets.zero,
                children: [
                  _DesktopHero(
                    daylight: daylight,
                    unit: unit,
                    isToday: isToday,
                    forecast: forecast,
                    day: selectedDay,
                    onOpenSettings: () =>
                        setState(() => _settingsOpen = true),
                    arc: WeatherDayArcCard(
                      day: selectedDay,
                      liveNow: isToday,
                      flush: true,
                      sceneHeight: _desktopSceneH,
                      fxKind: isToday
                          ? forecast.condition.fx
                          : (selectedDay?.condition.fx ??
                              forecast.condition.fx),
                      windSpeedKmh: isToday
                          ? forecast.windSpeedKmh
                          : (selectedDay?.windMaxKmh ??
                              forecast.windSpeedKmh),
                      windDirectionDeg: forecast.windDirectionDeg,
                      cloudCover: forecast.cloudCover,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (metrics.isNotEmpty) ...[
                          _DesktopMetricsStrip(
                            items: metrics,
                            graphMetric: graphMetric,
                            onGraphMetric: _toggleGraphMetric,
                          ),
                          const SizedBox(height: 20),
                        ],
                        _SectionLabel(
                          graphMetric == _HourlyGraphMetric.precipChance
                              ? (isToday
                                  ? 'Precip chance by hour'
                                  : 'Precip chance')
                              : (isToday ? 'Today by hour' : 'By hour'),
                        ),
                        const SizedBox(height: 10),
                        AnimatedSize(
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topCenter,
                          child: graphMetric == null
                              ? const SizedBox(width: double.infinity)
                              : Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: _HourlyGraph(
                                    hours: hours,
                                    unit: unit,
                                    metric: graphMetric,
                                    highlightNow: isToday,
                                    height: 156,
                                  ),
                                ),
                        ),
                        _HourlyStrip(
                          hours: hours,
                          unit: unit,
                          metric: graphMetric ??
                              _HourlyGraphMetric.temperature,
                          highlightNow: isToday,
                        ),
                        const SizedBox(height: 24),
                        const _SectionLabel('This week'),
                        const SizedBox(height: 12),
                        _DesktopWeekStrip(
                          forecast: forecast,
                          unit: unit,
                          selectedIndex: dayIndex,
                          onSelect: _selectDay,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (showNews) ...[
              _NewsResizeHandle(
                onDrag: (deltaDy) {
                  final base = _newsHeight ?? newsH;
                  // Drag up (negative dy) → taller news.
                  setState(() {
                    _newsHeight = (base - deltaDy)
                        .clamp(_newsMinH, maxNews)
                        .toDouble();
                  });
                },
              ),
              SizedBox(
                height: newsH,
                child: HomeNewsDock(
                  state: widget.state,
                  twoRows: twoNewsRows,
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  List<Widget> _buildLocationSection() {
    return [
      const _SectionLabel('Location'),
      const SizedBox(height: 8),
      TextField(
        controller: _locationCtrl,
        enabled: !_busy,
        onChanged: _onQueryChanged,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          isDense: true,
          hintText: 'City or place',
          prefixIcon: const Icon(Icons.place_outlined, size: 18),
          suffixIcon: _searching
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : null,
        ),
      ),
      if (_hits.isNotEmpty) ...[
        const SizedBox(height: 6),
        ..._hits.map(
          (hit) => MouseRegion(
            cursor: SystemMouseCursors.click,
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(hit.label),
              onTap: _busy ? null : () => unawaited(_pickPlace(hit)),
            ),
          ),
        ),
      ],
      const SizedBox(height: 4),
      Align(
        alignment: Alignment.centerLeft,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: TextButton.icon(
            onPressed: _busy ? null : () => unawaited(_useIp()),
            icon: const Icon(Icons.my_location_rounded, size: 18),
            label: const Text('Use my IP'),
          ),
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 8),
        Text(
          _error!,
          style: TextStyle(color: PrivetTheme.danger, fontSize: 12),
        ),
      ],
    ];
  }
}

class _WeatherPanelChrome extends StatelessWidget {
  const _WeatherPanelChrome({
    this.onClose,
    this.title,
    this.leading,
    this.showBack = false,
    this.onBack,
    this.onOpenSettings,
  }) : assert(title != null || leading != null);

  final String? title;
  final Widget? leading;
  final VoidCallback? onClose;
  final bool showBack;
  final VoidCallback? onBack;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 12, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showBack)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: IconButton(
                tooltip: 'Back',
                onPressed: onBack,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
            ),
          Expanded(
            child: leading ??
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    title!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: PrivetTheme.paper,
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
          ),
          if (onOpenSettings != null)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: IconButton(
                tooltip: 'Settings',
                onPressed: onOpenSettings,
                icon: const Icon(Icons.settings_outlined),
              ),
            ),
          if (onClose != null)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: IconButton(
                tooltip: 'Close',
                onPressed: onClose,
                icon: const Icon(Icons.close_rounded),
              ),
            ),
        ],
      ),
    );
  }
}

/// Conditions on one chrome-height line (does not grow the header).
/// City/country are omitted — location is only in Settings.
class _WeatherHeroSummary extends StatelessWidget {
  const _WeatherHeroSummary({
    required this.unit,
    required this.isToday,
    required this.forecast,
    this.day,
  });

  final WeatherUnit unit;
  final bool isToday;
  final WeatherForecast forecast;
  final WeatherDayPoint? day;

  @override
  Widget build(BuildContext context) {
    final metaStyle = TextStyle(
      color: PrivetTheme.mist,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      height: 1.1,
    );

    if (isToday) {
      final cond = forecast.condition;
      final precipChance = forecast.today?.precipProbabilityMax ?? 0;
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(cond.icon, size: 20, color: PrivetTheme.signal),
            const SizedBox(width: 5),
            Text(
              formatTempC(forecast.temperatureC, unit),
              style: TextStyle(
                color: PrivetTheme.paper,
                fontSize: 18,
                fontWeight: FontWeight.w800,
                height: 1.1,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                '${cond.label}'
                '  ·  Precip $precipChance%',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: metaStyle,
              ),
            ),
          ],
        ),
      );
    }

    final selected = day;
    if (selected == null) {
      return const SizedBox(height: 28);
    }
    // High/Low sit outside Flexible so they never get clipped by ellipsis.
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(selected.condition.icon, size: 18, color: PrivetTheme.signal),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              '${DateFormat.MMMd().format(selected.date)}'
              '  ·  ${selected.condition.label}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: metaStyle,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            'High ${formatTempC(selected.tempMaxC, unit)}'
            '  ·  Low ${formatTempC(selected.tempMinC, unit)}',
            style: metaStyle,
          ),
        ],
      ),
    );
  }
}

/// Top of the weather sheet: sky wash → panel, chrome over the weather.
class _WeatherSkyHero extends StatelessWidget {
  const _WeatherSkyHero({
    required this.daylight,
    required this.summary,
    required this.onOpenSettings,
    required this.child,
    this.onClose,
  });

  final bool daylight;
  final Widget summary;
  final VoidCallback onOpenSettings;
  final VoidCallback? onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final skyTop = daylight
        ? Color.lerp(PrivetTheme.signal, PrivetTheme.panel, 0.78)!
        : Color.lerp(const Color(0xFF243044), PrivetTheme.panel, 0.42)!;
    final skyMid = daylight
        ? Color.lerp(PrivetTheme.signal, PrivetTheme.panel, 0.9)!
        : Color.lerp(const Color(0xFF1A2436), PrivetTheme.panel, 0.55)!;

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            skyTop,
            skyMid,
            PrivetTheme.panel,
          ],
          stops: const [0.0, 0.55, 1.0],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WeatherPanelChrome(
            leading: summary,
            onOpenSettings: onOpenSettings,
            onClose: onClose,
          ),
          child,
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        color: PrivetTheme.mist,
        fontSize: 12,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.4,
      ),
    );
  }
}

/// Location + unit pickers — opened via the panel gear icon.
class _WeatherUnitsSettings extends StatelessWidget {
  const _WeatherUnitsSettings({
    required this.state,
    required this.onChanged,
    required this.locationSection,
  });

  final PrivetState state;
  final VoidCallback onChanged;
  final List<Widget> locationSection;

  Widget _choices<T>({
    required List<T> values,
    required T selected,
    required String Function(T) label,
    required Future<void> Function(T) onPick,
  }) {
    return Row(
      children: [
        for (var i = 0; i < values.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: _SettingsUnitButton(
              label: label(values[i]),
              selected: selected == values[i],
              onTap: () async {
                await onPick(values[i]);
                onChanged();
              },
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      children: [
        ...locationSection,
        const SizedBox(height: 22),
        _SettingsUnitRow(
          title: 'Temperature',
          child: _choices<WeatherUnit>(
            values: WeatherUnit.values,
            selected: state.weatherUnit,
            label: (u) => u.settingsLabel,
            onPick: state.setWeatherUnit,
          ),
        ),
        const SizedBox(height: 18),
        _SettingsUnitRow(
          title: 'Wind speed',
          child: _choices<WeatherWindUnit>(
            values: WeatherWindUnit.values,
            selected: state.weatherWindUnit,
            label: (u) => u.settingsLabel,
            onPick: state.setWeatherWindUnit,
          ),
        ),
        const SizedBox(height: 18),
        _SettingsUnitRow(
          title: 'Pressure',
          child: _choices<WeatherPressureUnit>(
            values: WeatherPressureUnit.values,
            selected: state.weatherPressureUnit,
            label: (u) => u.settingsLabel,
            onPick: state.setWeatherPressureUnit,
          ),
        ),
        const SizedBox(height: 18),
        _SettingsUnitRow(
          title: 'Rain / snow',
          child: _choices<WeatherPrecipUnit>(
            values: WeatherPrecipUnit.values,
            selected: state.weatherPrecipUnit,
            label: (u) => u.settingsLabel,
            onPick: state.setWeatherPrecipUnit,
          ),
        ),
      ],
    );
  }
}

class _SettingsUnitRow extends StatelessWidget {
  const _SettingsUnitRow({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: TextStyle(
            color: PrivetTheme.mist,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        child,
      ],
    );
  }
}

class _SettingsUnitButton extends StatelessWidget {
  const _SettingsUnitButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Material(
        color: selected
            ? PrivetTheme.signal.withValues(alpha: 0.18)
            : PrivetTheme.panel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: selected ? PrivetTheme.signal : PrivetTheme.line,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          mouseCursor: SystemMouseCursors.click,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: selected ? PrivetTheme.signal : PrivetTheme.paper,
                fontSize: 12,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _openIqairMap(String mapUrl) async {
  final uri = Uri.tryParse(mapUrl);
  if (uri == null) return;
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

class _ErrorBody extends StatelessWidget {
  const _ErrorBody({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 40, color: PrivetTheme.mist),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: PrivetTheme.mist),
            ),
            const SizedBox(height: 16),
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: FilledButton(onPressed: onRetry, child: const Text('Retry')),
            ),
          ],
        ),
      ),
    );
  }
}

List<_StatItem> _todayStatItems({
  required WeatherForecast forecast,
  required WeatherUnit unit,
  required WeatherWindUnit windUnit,
  required WeatherPressureUnit pressureUnit,
  required WeatherPrecipUnit precipUnit,
}) {
  final precipChance = forecast.today?.precipProbabilityMax ?? 0;
  final aq = forecast.airQuality;
  return [
    _StatItem(
      Icons.umbrella_outlined,
      'Precip chance',
      '$precipChance%',
      metric: _HourlyGraphMetric.precipChance,
    ),
    _StatItem(
      Icons.thermostat_rounded,
      'Feels like',
      formatTempC(forecast.apparentC, unit),
      metric: _HourlyGraphMetric.temperature,
    ),
    if (aq != null) ...[
      _StatItem(
        Icons.masks_outlined,
        'Air quality',
        aq.displayUs,
        valueColor: aq.usColor,
        mapUrl: aq.mapUrl,
      ),
      if (aq.displayPm25 != null)
        _StatItem(
          Icons.blur_on_rounded,
          'PM2.5',
          aq.displayPm25!,
        ),
    ],
    _StatItem(
      Icons.water_drop_outlined,
      'Humidity',
      '${forecast.humidity}%',
    ),
    _StatItem(
      Icons.air_rounded,
      'Wind',
      formatWindKmh(forecast.windSpeedKmh, windUnit),
      windDirectionDeg: forecast.windDirectionDeg,
    ),
    _StatItem(
      Icons.waves_rounded,
      'Gusts',
      formatWindKmh(forecast.windGustsKmh, windUnit),
    ),
    _StatItem(
      Icons.speed_rounded,
      'Pressure',
      formatPressureHpa(forecast.pressureHpa, pressureUnit),
    ),
    _StatItem(
      Icons.cloud_queue_rounded,
      'Clouds',
      '${forecast.cloudCover}%',
    ),
    _StatItem(
      Icons.water_drop,
      'Precip',
      formatPrecipMm(forecast.precipitationMm, precipUnit),
    ),
    if (forecast.snowfallCm > 0)
      _StatItem(
        Icons.ac_unit_rounded,
        'Snow',
        formatSnowCm(forecast.snowfallCm, precipUnit),
      )
    else
      _StatItem(
        Icons.landscape_outlined,
        'Elevation',
        forecast.elevationM == null
            ? '—'
            : '${forecast.elevationM!.round()} m',
      ),
  ];
}

List<_StatItem> _dayStatItems({
  required WeatherDayPoint day,
  required WeatherUnit unit,
  required WeatherWindUnit windUnit,
  required WeatherPrecipUnit precipUnit,
}) {
  final timeFmt = DateFormat.Hm();
  return [
    _StatItem(
      Icons.umbrella_outlined,
      'Precip chance',
      '${day.precipProbabilityMax}%',
      metric: _HourlyGraphMetric.precipChance,
    ),
    _StatItem(
      Icons.thermostat_rounded,
      'High / low',
      '${formatTempC(day.tempMaxC, unit)} / ${formatTempC(day.tempMinC, unit)}',
      metric: _HourlyGraphMetric.temperature,
    ),
    _StatItem(
      Icons.water_drop_outlined,
      'Precip',
      formatPrecipMm(day.precipSumMm, precipUnit),
    ),
    _StatItem(
      Icons.air_rounded,
      'Wind max',
      formatWindKmh(day.windMaxKmh, windUnit),
    ),
    _StatItem(
      Icons.wb_sunny_outlined,
      'Sunrise',
      timeFmt.format(day.sunrise),
    ),
    _StatItem(
      Icons.nightlight_round,
      'Sunset',
      timeFmt.format(day.sunset),
    ),
  ];
}

class _StatsGrid extends StatelessWidget {
  const _StatsGrid({
    required this.forecast,
    required this.unit,
    required this.windUnit,
    required this.pressureUnit,
    required this.precipUnit,
    required this.graphMetric,
    required this.onGraphMetric,
  });

  final WeatherForecast forecast;
  final WeatherUnit unit;
  final WeatherWindUnit windUnit;
  final WeatherPressureUnit pressureUnit;
  final WeatherPrecipUnit precipUnit;
  final _HourlyGraphMetric? graphMetric;
  final ValueChanged<_HourlyGraphMetric> onGraphMetric;

  @override
  Widget build(BuildContext context) {
    return _StatGridView(
      items: _todayStatItems(
        forecast: forecast,
        unit: unit,
        windUnit: windUnit,
        pressureUnit: pressureUnit,
        precipUnit: precipUnit,
      ),
      wideCrossAxisCount: 4,
      wideAspect: 1.35,
      narrowAspect: 1.85,
      graphMetric: graphMetric,
      onGraphMetric: onGraphMetric,
    );
  }
}

class _StatItem {
  const _StatItem(
    this.icon,
    this.label,
    this.value, {
    this.metric,
    this.windDirectionDeg,
    this.valueColor,
    this.mapUrl,
  });
  final IconData icon;
  final String label;
  final String value;
  final _HourlyGraphMetric? metric;

  /// Meteorological "from" degrees — when set, value row shows a compass.
  final double? windDirectionDeg;

  /// Optional tint for the value text (e.g. AQI band color).
  final Color? valueColor;

  /// When set, tile opens this IQAir page in the browser.
  final String? mapUrl;

  bool get isInteractive => metric != null || mapUrl != null;
}

class _StatGridView extends StatelessWidget {
  const _StatGridView({
    required this.items,
    required this.wideCrossAxisCount,
    required this.wideAspect,
    required this.narrowAspect,
    required this.graphMetric,
    required this.onGraphMetric,
  });

  final List<_StatItem> items;
  final int wideCrossAxisCount;
  final double wideAspect;
  final double narrowAspect;
  final _HourlyGraphMetric? graphMetric;
  final ValueChanged<_HourlyGraphMetric> onGraphMetric;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cross =
            constraints.maxWidth >= 440 ? wideCrossAxisCount : 2;
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: items.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cross,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: cross == wideCrossAxisCount
                ? wideAspect
                : narrowAspect,
          ),
          itemBuilder: (context, i) {
            final item = items[i];
            final selected =
                item.metric != null && item.metric == graphMetric;
            if (!item.isInteractive) {
              return _StatTile(
                item: item,
                selected: false,
                hovered: false,
                chartHint: false,
              );
            }
            return _TappableStatTile(
              item: item,
              selected: selected,
              onTap: () {
                if (item.metric != null) {
                  onGraphMetric(item.metric!);
                  return;
                }
                final url = item.mapUrl;
                if (url != null) unawaited(_openIqairMap(url));
              },
            );
          },
        );
      },
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.item,
    required this.selected,
    required this.hovered,
    required this.chartHint,
  });

  final _StatItem item;
  final bool selected;
  final bool hovered;
  final bool chartHint;

  @override
  Widget build(BuildContext context) {
    final accent = selected || hovered;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
      decoration: BoxDecoration(
        color: selected
            ? PrivetTheme.signal.withValues(alpha: 0.14)
            : hovered
                ? PrivetTheme.signal.withValues(alpha: 0.08)
                : PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accent
              ? PrivetTheme.signal.withValues(alpha: selected ? 1 : 0.7)
              : PrivetTheme.line,
          width: accent ? 1.4 : 1,
        ),
        boxShadow: hovered && !selected
            ? [
                BoxShadow(
                  color: PrivetTheme.signal.withValues(alpha: 0.18),
                  blurRadius: 10,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                item.icon,
                size: 15,
                color: accent
                    ? PrivetTheme.signal
                    : PrivetTheme.signal.withValues(alpha: 0.9),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: accent ? PrivetTheme.signal : PrivetTheme.mist,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (item.mapUrl != null)
                Icon(
                  Icons.open_in_new_rounded,
                  size: 14,
                  color: accent
                      ? PrivetTheme.signal
                      : PrivetTheme.mist.withValues(alpha: 0.85),
                )
              else if (chartHint)
                Icon(
                  selected
                      ? Icons.expand_less_rounded
                      : Icons.show_chart_rounded,
                  size: 14,
                  color: accent
                      ? PrivetTheme.signal
                      : PrivetTheme.mist.withValues(alpha: 0.85),
                ),
            ],
          ),
          const Spacer(),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Text(
                  item.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: item.valueColor ?? PrivetTheme.paper,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (item.windDirectionDeg != null) ...[
                const SizedBox(width: 4),
                _WindCompass(
                  degrees: item.windDirectionDeg!,
                  label: windCompass(item.windDirectionDeg!),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Compass rose: needle points where the wind comes from. Cardinal text is tiny.
class _WindCompass extends StatelessWidget {
  const _WindCompass({
    required this.degrees,
    required this.label,
  });

  final double degrees;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 34,
          height: 34,
          child: CustomPaint(
            painter: _WindCompassPainter(degrees: degrees),
          ),
        ),
        const SizedBox(height: 1),
        Text(
          label,
          style: TextStyle(
            color: PrivetTheme.mist.withValues(alpha: 0.85),
            fontSize: 9,
            fontWeight: FontWeight.w500,
            height: 1.0,
            letterSpacing: 0.2,
          ),
        ),
      ],
    );
  }
}

class _WindCompassPainter extends CustomPainter {
  _WindCompassPainter({required this.degrees});

  final double degrees;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = math.min(size.width, size.height) / 2 - 0.5;

    // Face
    canvas.drawCircle(
      c,
      r,
      Paint()..color = PrivetTheme.panel.withValues(alpha: 0.9),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..color = PrivetTheme.line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.15,
    );

    // Cardinal ticks (N/E/S/W) + half-ticks.
    final tick = Paint()
      ..color = PrivetTheme.mist.withValues(alpha: 0.75)
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 8; i++) {
      final a = (i * 45 - 90) * math.pi / 180;
      final major = i.isEven;
      final inner = r * (major ? 0.62 : 0.72);
      final outer = r * (major ? 0.88 : 0.86);
      canvas.drawLine(
        Offset(c.dx + math.cos(a) * inner, c.dy + math.sin(a) * inner),
        Offset(c.dx + math.cos(a) * outer, c.dy + math.sin(a) * outer),
        tick..strokeWidth = major ? 1.35 : 0.9,
      );
    }

    // "N" at top.
    final nTp = TextPainter(
      text: TextSpan(
        text: 'N',
        style: TextStyle(
          color: PrivetTheme.mist,
          fontSize: 7.5,
          fontWeight: FontWeight.w800,
          height: 1,
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    nTp.paint(canvas, Offset(c.dx - nTp.width / 2, c.dy - r + 2.2));

    // Needle toward "from" bearing (Open-Meteo).
    final rad = (degrees - 90) * math.pi / 180;
    final ux = math.cos(rad);
    final uy = math.sin(rad);
    final px = -uy;
    final py = ux;

    final tip = Offset(c.dx + ux * r * 0.72, c.dy + uy * r * 0.72);
    final tail = Offset(c.dx - ux * r * 0.52, c.dy - uy * r * 0.52);
    final waist = Offset(c.dx - ux * r * 0.08, c.dy - uy * r * 0.08);

    // Tip half (where wind comes from).
    final tipPath = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(c.dx + px * r * 0.18, c.dy + py * r * 0.18)
      ..lineTo(waist.dx, waist.dy)
      ..lineTo(c.dx - px * r * 0.18, c.dy - py * r * 0.18)
      ..close();
    canvas.drawPath(tipPath, Paint()..color = PrivetTheme.signal);

    // Tail half (muted).
    final tailPath = Path()
      ..moveTo(tail.dx, tail.dy)
      ..lineTo(c.dx + px * r * 0.14, c.dy + py * r * 0.14)
      ..lineTo(waist.dx, waist.dy)
      ..lineTo(c.dx - px * r * 0.14, c.dy - py * r * 0.14)
      ..close();
    canvas.drawPath(
      tailPath,
      Paint()..color = PrivetTheme.mist.withValues(alpha: 0.55),
    );

    // Hub
    canvas.drawCircle(c, 2.0, Paint()..color = PrivetTheme.paper);
    canvas.drawCircle(
      c,
      2.0,
      Paint()
        ..color = PrivetTheme.signal
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );
  }

  @override
  bool shouldRepaint(covariant _WindCompassPainter oldDelegate) =>
      oldDelegate.degrees != degrees;
}

class _TappableStatTile extends StatefulWidget {
  const _TappableStatTile({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final _StatItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_TappableStatTile> createState() => _TappableStatTileState();
}

class _TappableStatTileState extends State<_TappableStatTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(12),
          mouseCursor: SystemMouseCursors.click,
          hoverColor: Colors.transparent,
          splashColor: PrivetTheme.signal.withValues(alpha: 0.12),
          highlightColor: PrivetTheme.signal.withValues(alpha: 0.06),
          child: _StatTile(
            item: widget.item,
            selected: widget.selected,
            hovered: _hovered,
            chartHint: widget.item.metric != null,
          ),
        ),
      ),
    );
  }
}

class _DayStatsGrid extends StatelessWidget {
  const _DayStatsGrid({
    required this.day,
    required this.unit,
    required this.windUnit,
    required this.precipUnit,
    required this.graphMetric,
    required this.onGraphMetric,
  });

  final WeatherDayPoint day;
  final WeatherUnit unit;
  final WeatherWindUnit windUnit;
  final WeatherPrecipUnit precipUnit;
  final _HourlyGraphMetric? graphMetric;
  final ValueChanged<_HourlyGraphMetric> onGraphMetric;

  @override
  Widget build(BuildContext context) {
    return _StatGridView(
      items: _dayStatItems(
        day: day,
        unit: unit,
        windUnit: windUnit,
        precipUnit: precipUnit,
      ),
      wideCrossAxisCount: 3,
      wideAspect: 1.7,
      narrowAspect: 2.1,
      graphMetric: graphMetric,
      onGraphMetric: onGraphMetric,
    );
  }
}

class _HourlyGraph extends StatelessWidget {
  const _HourlyGraph({
    required this.hours,
    required this.unit,
    required this.metric,
    required this.highlightNow,
    this.height = 148,
  });

  final List<WeatherHourPoint> hours;
  final WeatherUnit unit;
  final _HourlyGraphMetric metric;
  final bool highlightNow;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (hours.isEmpty) {
      return const SizedBox.shrink();
    }
    final nowIndex = highlightNow ? _nearestHourIndex(hours) : -1;
    return Container(
      height: height,
      padding: const EdgeInsets.fromLTRB(10, 12, 12, 8),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: CustomPaint(
        painter: _HourlyGraphPainter(
          hours: hours,
          unit: unit,
          metric: metric,
          nowIndex: nowIndex,
          signal: PrivetTheme.signal,
          mist: PrivetTheme.mist,
          paper: PrivetTheme.paper,
          line: PrivetTheme.line,
          ink: PrivetTheme.ink,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

int _nearestHourIndex(List<WeatherHourPoint> hours) {
  if (hours.isEmpty) return 0;
  final now = DateTime.now();
  var best = 0;
  var bestAbs = 1 << 30;
  for (var i = 0; i < hours.length; i++) {
    final abs = hours[i].time.difference(now).inMinutes.abs();
    if (abs < bestAbs) {
      bestAbs = abs;
      best = i;
    }
  }
  return best;
}

class _HourlyGraphPainter extends CustomPainter {
  _HourlyGraphPainter({
    required this.hours,
    required this.unit,
    required this.metric,
    required this.nowIndex,
    required this.signal,
    required this.mist,
    required this.paper,
    required this.line,
    required this.ink,
  });

  final List<WeatherHourPoint> hours;
  final WeatherUnit unit;
  final _HourlyGraphMetric metric;
  final int nowIndex;
  final Color signal;
  final Color mist;
  final Color paper;
  final Color line;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    if (hours.isEmpty) return;

    const leftPad = 34.0;
    const rightPad = 8.0;
    const topPad = 10.0;
    const bottomPad = 22.0;
    final plot = Rect.fromLTRB(
      leftPad,
      topPad,
      size.width - rightPad,
      size.height - bottomPad,
    );
    if (plot.width <= 0 || plot.height <= 0) return;

    final isPrecip = metric == _HourlyGraphMetric.precipChance;
    late final double minY;
    late final double maxY;
    if (isPrecip) {
      minY = 0;
      maxY = 100;
    } else {
      var lo = hours.first.temperatureC;
      var hi = lo;
      for (final h in hours) {
        lo = math.min(lo, h.temperatureC);
        hi = math.max(hi, h.temperatureC);
      }
      if ((hi - lo).abs() < 1) {
        lo -= 1;
        hi += 1;
      } else {
        final pad = (hi - lo) * 0.18;
        lo -= pad;
        hi += pad;
      }
      minY = lo;
      maxY = hi;
    }

    final gridPaint = Paint()
      ..color = line.withValues(alpha: 0.7)
      ..strokeWidth = 1;
    final labelStyle = TextStyle(
      color: mist,
      fontSize: 10,
      fontWeight: FontWeight.w600,
    );

    // Horizontal guides + Y labels.
    for (var g = 0; g < 3; g++) {
      final t = g / 2;
      final y = plot.bottom - plot.height * t;
      canvas.drawLine(
        Offset(plot.left, y),
        Offset(plot.right, y),
        gridPaint,
      );
      final value = minY + (maxY - minY) * t;
      final text = isPrecip
          ? '${value.round()}%'
          : formatTempC(value, unit);
      final tp = TextPainter(
        text: TextSpan(text: text, style: labelStyle),
        textDirection: ui.TextDirection.ltr,
      )..layout(maxWidth: leftPad - 4);
      tp.paint(
        canvas,
        Offset(plot.left - tp.width - 6, y - tp.height / 2),
      );
    }

    final n = hours.length;
    double xAt(int i) {
      if (n <= 1) return plot.center.dx;
      return plot.left + plot.width * (i / (n - 1));
    }

    double yAt(double value) {
      final t = ((value - minY) / (maxY - minY)).clamp(0.0, 1.0);
      return plot.bottom - plot.height * t;
    }

    if (isPrecip) {
      final barW = math.min(14.0, plot.width / math.max(n * 1.35, 1));
      for (var i = 0; i < n; i++) {
        final p = hours[i].precipProbability.clamp(0, 100);
        if (p <= 0) continue;
        final x = xAt(i);
        final top = yAt(p.toDouble());
        final rect = RRect.fromRectAndRadius(
          Rect.fromLTRB(x - barW / 2, top, x + barW / 2, plot.bottom),
          const Radius.circular(3),
        );
        final isNow = i == nowIndex;
        canvas.drawRRect(
          rect,
          Paint()
            ..color = (isNow ? signal : signal.withValues(alpha: 0.55)),
        );
      }
    } else {
      final path = Path();
      final fill = Path();
      for (var i = 0; i < n; i++) {
        final x = xAt(i);
        final y = yAt(hours[i].temperatureC);
        if (i == 0) {
          path.moveTo(x, y);
          fill.moveTo(x, plot.bottom);
          fill.lineTo(x, y);
        } else {
          path.lineTo(x, y);
          fill.lineTo(x, y);
        }
      }
      fill.lineTo(xAt(n - 1), plot.bottom);
      fill.close();
      canvas.drawPath(
        fill,
        Paint()
          ..shader = ui.Gradient.linear(
            Offset(plot.left, plot.top),
            Offset(plot.left, plot.bottom),
            [
              signal.withValues(alpha: 0.28),
              signal.withValues(alpha: 0.02),
            ],
          ),
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = signal
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
      for (var i = 0; i < n; i++) {
        if (i != nowIndex && i % 3 != 0 && i != 0 && i != n - 1) continue;
        final x = xAt(i);
        final y = yAt(hours[i].temperatureC);
        canvas.drawCircle(
          Offset(x, y),
          i == nowIndex ? 4.2 : 2.6,
          Paint()..color = i == nowIndex ? signal : paper,
        );
        if (i == nowIndex) {
          canvas.drawCircle(
            Offset(x, y),
            4.2,
            Paint()
              ..color = ink
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5,
          );
        }
      }
    }

    // Now marker line.
    if (nowIndex >= 0 && nowIndex < n) {
      final x = xAt(nowIndex);
      canvas.drawLine(
        Offset(x, plot.top),
        Offset(x, plot.bottom),
        Paint()
          ..color = signal.withValues(alpha: 0.35)
          ..strokeWidth = 1.2,
      );
    }

    // X labels — a few hour ticks.
    final fmt = DateFormat.Hm();
    final labelEvery = n <= 8 ? 2 : (n <= 16 ? 3 : 4);
    for (var i = 0; i < n; i++) {
      final show = i == 0 ||
          i == n - 1 ||
          i == nowIndex ||
          i % labelEvery == 0;
      if (!show) continue;
      final label = (i == nowIndex) ? 'Now' : fmt.format(hours[i].time);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: labelStyle.copyWith(
            color: i == nowIndex ? signal : mist,
            fontWeight:
                i == nowIndex ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
        textDirection: ui.TextDirection.ltr,
      )..layout();
      final x = xAt(i) - tp.width / 2;
      tp.paint(
        canvas,
        Offset(
          x.clamp(plot.left - 4, plot.right - tp.width + 4),
          plot.bottom + 4,
        ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HourlyGraphPainter oldDelegate) {
    return oldDelegate.hours != hours ||
        oldDelegate.unit != unit ||
        oldDelegate.metric != metric ||
        oldDelegate.nowIndex != nowIndex ||
        oldDelegate.signal != signal ||
        oldDelegate.mist != mist ||
        oldDelegate.paper != paper ||
        oldDelegate.line != line ||
        oldDelegate.ink != ink;
  }
}

class _HourlyStrip extends StatefulWidget {
  const _HourlyStrip({
    required this.hours,
    required this.unit,
    required this.metric,
    required this.highlightNow,
  });

  final List<WeatherHourPoint> hours;
  final WeatherUnit unit;
  final _HourlyGraphMetric metric;
  final bool highlightNow;

  @override
  State<_HourlyStrip> createState() => _HourlyStripState();
}

class _HourlyStripState extends State<_HourlyStrip> {
  static const double _itemWidth = 64;
  static const double _separator = 8;

  final _ctrl = ScrollController();
  int? _dragPointer;
  double _dragOriginX = 0;
  double _dragOriginOffset = 0;
  bool _dragging = false;
  Object? _focusedHoursKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusCurrentHour());
  }

  @override
  void didUpdateWidget(covariant _HourlyStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hours, widget.hours) ||
        oldWidget.highlightNow != widget.highlightNow) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _focusCurrentHour());
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _focusCurrentHour() {
    if (!mounted || !_ctrl.hasClients || widget.hours.isEmpty) return;
    final key = Object.hash(
      widget.hours.length,
      widget.hours.first.time.millisecondsSinceEpoch,
      widget.hours.last.time.millisecondsSinceEpoch,
      widget.highlightNow,
    );
    // Avoid re-jumping while the user is dragging the same day strip.
    if (_focusedHoursKey == key && _dragging) return;
    _focusedHoursKey = key;

    final index =
        widget.highlightNow ? _nearestHourIndex(widget.hours) : 0;
    final stride = _itemWidth + _separator;
    // Pin "Now" near the left so the rest of the day (evening) is ahead.
    final target = (index * stride).clamp(0.0, _ctrl.position.maxScrollExtent);
    _ctrl.jumpTo(target);
  }

  void _jumpByDrag(double dx) {
    if (!_ctrl.hasClients) return;
    final max = _ctrl.position.maxScrollExtent;
    // Drag right → reveal earlier hours (offset decreases).
    final next = (_dragOriginOffset - dx).clamp(0.0, max);
    _ctrl.jumpTo(next);
  }

  @override
  Widget build(BuildContext context) {
    final hours = widget.hours;
    if (hours.isEmpty) {
      return Text(
        'No hourly data for this day',
        style: TextStyle(color: PrivetTheme.mist, fontSize: 13),
      );
    }
    final fmt = DateFormat.Hm();
    final nowIndex = widget.highlightNow ? _nearestHourIndex(hours) : -1;
    final precipMode = widget.metric == _HourlyGraphMetric.precipChance;
    return SizedBox(
      height: 108,
      child: MouseRegion(
        cursor: _dragging
            ? SystemMouseCursors.grabbing
            : SystemMouseCursors.grab,
        child: Listener(
          onPointerDown: (e) {
            if (_dragPointer != null) return;
            if (!_ctrl.hasClients) return;
            _dragPointer = e.pointer;
            _dragOriginX = e.position.dx;
            _dragOriginOffset = _ctrl.offset;
            setState(() => _dragging = true);
          },
          onPointerMove: (e) {
            if (e.pointer != _dragPointer) return;
            _jumpByDrag(e.position.dx - _dragOriginX);
          },
          onPointerUp: (e) {
            if (e.pointer != _dragPointer) return;
            _dragPointer = null;
            if (mounted) setState(() => _dragging = false);
          },
          onPointerCancel: (e) {
            if (e.pointer != _dragPointer) return;
            _dragPointer = null;
            if (mounted) setState(() => _dragging = false);
          },
          child: ListView.separated(
            controller: _ctrl,
            scrollDirection: Axis.horizontal,
            // Manual mouse drag above — disable built-in scroll physics so
            // the parent vertical ListView does not steal the gesture.
            physics: const NeverScrollableScrollPhysics(),
            itemCount: hours.length,
            separatorBuilder: (_, _) => const SizedBox(width: _separator),
            itemBuilder: (context, i) {
              final h = hours[i];
              final isNow = i == nowIndex;
              final dayPart = h.time.hour >= 6 && h.time.hour < 20;
              final cond = h.condition(isDay: dayPart);
              return Container(
                width: _itemWidth,
                padding:
                    const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                decoration: BoxDecoration(
                  color: isNow
                      ? PrivetTheme.signal.withValues(alpha: 0.14)
                      : PrivetTheme.panelElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isNow ? PrivetTheme.signal : PrivetTheme.line,
                  ),
                ),
                child: Column(
                  children: [
                    Text(
                      isNow ? 'Now' : fmt.format(h.time),
                      style: TextStyle(
                        color: isNow ? PrivetTheme.signal : PrivetTheme.mist,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Icon(
                      precipMode
                          ? Icons.umbrella_outlined
                          : cond.icon,
                      size: 22,
                      color: isNow ? PrivetTheme.signal : PrivetTheme.paper,
                    ),
                    const Spacer(),
                    Text(
                      precipMode
                          ? '${h.precipProbability}%'
                          : formatTempC(h.temperatureC, widget.unit),
                      style: TextStyle(
                        color: precipMode
                            ? PrivetTheme.signal
                            : PrivetTheme.paper,
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                      ),
                    ),
                    Text(
                      precipMode
                          ? formatTempC(h.temperatureC, widget.unit)
                          : '${h.precipProbability}%',
                      style: TextStyle(
                        color: PrivetTheme.mist,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Drag handle above the desktop news dock — pull up toward the day arc,
/// down to a single news row.
class _NewsResizeHandle extends StatelessWidget {
  const _NewsResizeHandle({required this.onDrag});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpDown,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (details) => onDrag(details.delta.dy),
        child: SizedBox(
          height: _WeatherPanelState._newsHandleH,
          width: double.infinity,
          child: Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: PrivetTheme.mist.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desktop home hero: full-bleed day-arc on top, temp summary under it.
/// City/country are omitted — location is only in Settings.
class _DesktopHero extends StatelessWidget {
  const _DesktopHero({
    required this.daylight,
    required this.unit,
    required this.isToday,
    required this.forecast,
    required this.day,
    required this.onOpenSettings,
    required this.arc,
  });

  final bool daylight;
  final WeatherUnit unit;
  final bool isToday;
  final WeatherForecast forecast;
  final WeatherDayPoint? day;
  final VoidCallback onOpenSettings;
  final Widget arc;

  @override
  Widget build(BuildContext context) {
    final skyTop = daylight
        ? Color.lerp(PrivetTheme.signal, PrivetTheme.panel, 0.78)!
        : Color.lerp(const Color(0xFF243044), PrivetTheme.panel, 0.42)!;
    final skyMid = daylight
        ? Color.lerp(PrivetTheme.signal, PrivetTheme.panel, 0.9)!
        : Color.lerp(const Color(0xFF1A2436), PrivetTheme.panel, 0.55)!;

    final condition = isToday
        ? forecast.condition
        : (day?.condition ?? forecast.condition);
    final primaryTemp = isToday
        ? formatTempC(forecast.temperatureC, unit)
        : day == null
            ? '—'
            : formatTempC(day!.tempMaxC, unit);
    final dayLabel = isToday
        ? 'Today'
        : (day == null ? '' : DateFormat.EEEE().format(day!.date));

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [skyTop, skyMid, PrivetTheme.panel],
          stops: const [0.0, 0.55, 1.0],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: IconButton(
                  tooltip: 'Settings',
                  onPressed: onOpenSettings,
                  icon: const Icon(Icons.settings_outlined),
                ),
              ),
            ),
          ),
          // Stick figure / day scene — always top band, always full width.
          arc,
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  primaryTemp,
                  style: GoogleFonts.syne(
                    color: PrivetTheme.paper,
                    fontSize: 64,
                    fontWeight: FontWeight.w800,
                    height: 0.92,
                    letterSpacing: -2.0,
                  ),
                ),
                const SizedBox(width: 18),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (dayLabel.isNotEmpty)
                          Text(
                            dayLabel,
                            style: TextStyle(
                              color: PrivetTheme.mist,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.5,
                            ),
                          ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Icon(
                              condition.icon,
                              size: 20,
                              color: PrivetTheme.signal,
                            ),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                condition.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: PrivetTheme.paper,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            if (isToday)
                              'Precip ${forecast.today?.precipProbabilityMax ?? 0}%',
                            if (day != null)
                              'High ${formatTempC(day!.tempMaxC, unit)}  ·  Low ${formatTempC(day!.tempMinC, unit)}',
                          ].join('  ·  '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Horizontal metrics row — replaces the mobile square grid on desktop.
class _DesktopMetricsStrip extends StatelessWidget {
  const _DesktopMetricsStrip({
    required this.items,
    required this.graphMetric,
    required this.onGraphMetric,
  });

  final List<_StatItem> items;
  final _HourlyGraphMetric? graphMetric;
  final ValueChanged<_HourlyGraphMetric> onGraphMetric;

  @override
  Widget build(BuildContext context) {
    // Prefer a readable primary band; fold extras on very narrow panes via wrap.
    final primary = items.length <= 6 ? items : items.take(6).toList();
    return Container(
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: PrivetTheme.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < primary.length; i++) ...[
              if (i > 0)
                VerticalDivider(
                  width: 1,
                  thickness: 1,
                  color: PrivetTheme.line,
                ),
              Expanded(
                child: _DesktopMetricCell(
                  item: primary[i],
                  selected: primary[i].metric != null &&
                      primary[i].metric == graphMetric,
                  onTap: !primary[i].isInteractive
                      ? null
                      : () {
                          final item = primary[i];
                          if (item.metric != null) {
                            onGraphMetric(item.metric!);
                            return;
                          }
                          final url = item.mapUrl;
                          if (url != null) unawaited(_openIqairMap(url));
                        },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DesktopMetricCell extends StatefulWidget {
  const _DesktopMetricCell({
    required this.item,
    required this.selected,
    this.onTap,
  });

  final _StatItem item;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_DesktopMetricCell> createState() => _DesktopMetricCellState();
}

class _DesktopMetricCellState extends State<_DesktopMetricCell> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final interactive = widget.onTap != null;
    final accent = widget.selected || (_hovered && interactive);
    final body = AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      color: widget.selected
          ? PrivetTheme.signal.withValues(alpha: 0.12)
          : _hovered && interactive
              ? PrivetTheme.signal.withValues(alpha: 0.06)
              : Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            children: [
              Icon(
                widget.item.icon,
                size: 14,
                color: accent
                    ? PrivetTheme.signal
                    : PrivetTheme.mist.withValues(alpha: 0.95),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  widget.item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: accent ? PrivetTheme.signal : PrivetTheme.mist,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.15,
                  ),
                ),
              ),
              if (widget.item.mapUrl != null)
                Icon(
                  Icons.open_in_new_rounded,
                  size: 13,
                  color: accent
                      ? PrivetTheme.signal
                      : PrivetTheme.mist.withValues(alpha: 0.7),
                )
              else if (interactive)
                Icon(
                  widget.selected
                      ? Icons.expand_less_rounded
                      : Icons.show_chart_rounded,
                  size: 13,
                  color: accent
                      ? PrivetTheme.signal
                      : PrivetTheme.mist.withValues(alpha: 0.7),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Text(
                  widget.item.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: widget.item.valueColor ?? PrivetTheme.paper,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              if (widget.item.windDirectionDeg != null) ...[
                const SizedBox(width: 4),
                _WindCompass(
                  degrees: widget.item.windDirectionDeg!,
                  label: windCompass(widget.item.windDirectionDeg!),
                ),
              ],
            ],
          ),
        ],
      ),
    );

    if (!interactive) return body;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          mouseCursor: SystemMouseCursors.click,
          hoverColor: Colors.transparent,
          splashColor: PrivetTheme.signal.withValues(alpha: 0.1),
          highlightColor: PrivetTheme.signal.withValues(alpha: 0.05),
          child: body,
        ),
      ),
    );
  }
}

/// Classic desktop week: equal-width day columns.
class _DesktopWeekStrip extends StatelessWidget {
  const _DesktopWeekStrip({
    required this.forecast,
    required this.unit,
    required this.selectedIndex,
    required this.onSelect,
  });

  final WeatherForecast forecast;
  final WeatherUnit unit;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final dayFmt = DateFormat.E();
    return Container(
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: PrivetTheme.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < forecast.daily.length; i++) ...[
              if (i > 0)
                VerticalDivider(
                  width: 1,
                  thickness: 1,
                  color: PrivetTheme.line.withValues(alpha: 0.85),
                ),
              Expanded(
                child: _DesktopDayColumn(
                  day: forecast.daily[i],
                  unit: unit,
                  label: WeatherForecast.isSameCalendarDay(
                          forecast.daily[i].date, now)
                      ? 'Today'
                      : dayFmt.format(forecast.daily[i].date),
                  selected: i == selectedIndex,
                  onTap: () => onSelect(i),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DesktopDayColumn extends StatefulWidget {
  const _DesktopDayColumn({
    required this.day,
    required this.unit,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final WeatherDayPoint day;
  final WeatherUnit unit;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_DesktopDayColumn> createState() => _DesktopDayColumnState();
}

class _DesktopDayColumnState extends State<_DesktopDayColumn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final accent = selected || _hovered;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          mouseCursor: SystemMouseCursors.click,
          hoverColor: Colors.transparent,
          splashColor: PrivetTheme.signal.withValues(alpha: 0.1),
          highlightColor: PrivetTheme.signal.withValues(alpha: 0.05),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            padding: const EdgeInsets.fromLTRB(6, 14, 6, 12),
            decoration: BoxDecoration(
              color: selected
                  ? PrivetTheme.signal.withValues(alpha: 0.12)
                  : _hovered
                      ? PrivetTheme.signal.withValues(alpha: 0.05)
                      : Colors.transparent,
              border: Border(
                bottom: BorderSide(
                  color: selected
                      ? PrivetTheme.signal
                      : Colors.transparent,
                  width: 2.5,
                ),
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: accent ? PrivetTheme.signal : PrivetTheme.mist,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(height: 10),
                Icon(
                  widget.day.condition.icon,
                  size: 26,
                  color: selected
                      ? PrivetTheme.signal
                      : PrivetTheme.paper.withValues(alpha: 0.92),
                ),
                const SizedBox(height: 10),
                Text(
                  formatTempC(widget.day.tempMaxC, widget.unit),
                  style: TextStyle(
                    color: PrivetTheme.paper,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  formatTempC(widget.day.tempMinC, widget.unit),
                  style: TextStyle(
                    color: PrivetTheme.mist,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 16,
                  child: widget.day.precipProbabilityMax > 0
                      ? Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.water_drop,
                              size: 11,
                              color: PrivetTheme.mist.withValues(alpha: 0.9),
                            ),
                            const SizedBox(width: 2),
                            Text(
                              '${widget.day.precipProbabilityMax}%',
                              style: TextStyle(
                                color: PrivetTheme.mist,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _WeekList extends StatelessWidget {
  const _WeekList({
    required this.forecast,
    required this.unit,
    required this.selectedIndex,
    required this.onSelect,
  });

  final WeatherForecast forecast;
  final WeatherUnit unit;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final dayFmt = DateFormat.E();
    return Column(
      children: [
        for (var i = 0; i < forecast.daily.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          Builder(
            builder: (context) {
              final day = forecast.daily[i];
              final isToday = WeatherForecast.isSameCalendarDay(day.date, now);
              final selected = i == selectedIndex;
              final label = isToday ? 'Today' : dayFmt.format(day.date);
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Material(
                  color: selected
                      ? PrivetTheme.signal.withValues(alpha: 0.12)
                      : PrivetTheme.panelElevated,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    onTap: () => onSelect(i),
                    borderRadius: BorderRadius.circular(12),
                    mouseCursor: SystemMouseCursors.click,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: selected
                              ? PrivetTheme.signal
                              : PrivetTheme.line,
                        ),
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 56,
                            child: Text(
                              label,
                              style: TextStyle(
                                color: selected
                                    ? PrivetTheme.signal
                                    : PrivetTheme.paper,
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          Icon(
                            day.condition.icon,
                            size: 22,
                            color: selected
                                ? PrivetTheme.signal
                                : PrivetTheme.paper.withValues(alpha: 0.9),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              day.condition.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: PrivetTheme.mist,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          if (day.precipProbabilityMax > 0) ...[
                            Icon(Icons.water_drop,
                                size: 12, color: PrivetTheme.mist),
                            const SizedBox(width: 2),
                            Text(
                              '${day.precipProbabilityMax}%',
                              style: TextStyle(
                                color: PrivetTheme.mist,
                                fontSize: 11,
                              ),
                            ),
                            const SizedBox(width: 10),
                          ],
                          Text(
                            formatTempC(day.tempMaxC, unit),
                            style: TextStyle(
                              color: PrivetTheme.paper,
                              fontWeight: FontWeight.w800,
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatTempC(day.tempMinC, unit),
                            style: TextStyle(
                              color: PrivetTheme.mist,
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}
