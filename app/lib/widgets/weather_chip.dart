import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../state.dart';
import '../theme.dart';
import '../util/low_resource.dart';
import '../util/weather.dart';
import 'weather_panel.dart';

/// Compact WeaWow-style weather pill for the inbox toolbar.
///
/// Tap opens the full week forecast panel. When [brand] is set, lays out
/// Privet on the left and the temperature chip on the right.
class WeatherChip extends StatefulWidget {
  const WeatherChip({
    super.key,
    required this.state,
    this.compact = false,
    this.brand,
    this.showWeather = true,
  });

  final PrivetState state;
  final bool compact;

  /// Privet wordmark shown on the left; weather sits opposite.
  final Widget? brand;

  /// When false, only [brand] is shown (desktop empty weather home).
  final bool showWeather;

  @override
  State<WeatherChip> createState() => _WeatherChipState();
}

class _WeatherChipState extends State<WeatherChip>
    with SingleTickerProviderStateMixin {
  WeatherSnapshot? _snapshot;
  String? _error;
  bool _loading = false;
  Timer? _refreshTimer;
  int _fetchGen = 0;

  late final AnimationController _pulse;
  late final Animation<double> _breathe;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3400),
    );
    _breathe = CurvedAnimation(parent: _pulse, curve: Curves.easeInOutSine);
    widget.state.sessionTick.addListener(_onPrefsChanged);
    privetLowResourceListenable.addListener(_syncMotion);
    _syncMotion();
    unawaited(_refresh());
    _refreshTimer = Timer.periodic(
      const Duration(minutes: 20),
      (_) => unawaited(_refresh(silent: true)),
    );
  }

  @override
  void dispose() {
    widget.state.sessionTick.removeListener(_onPrefsChanged);
    privetLowResourceListenable.removeListener(_syncMotion);
    _refreshTimer?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  void _onPrefsChanged() {
    if (!mounted) return;
    _syncMotion();
    setState(() {});
  }

  void _syncMotion() {
    final reduce = privetLowResource ||
        MediaQuery.maybeOf(context)?.disableAnimations == true;
    if (reduce) {
      if (_pulse.isAnimating) _pulse.stop();
      _pulse.value = 0.55;
      return;
    }
    if (!_pulse.isAnimating) {
      unawaited(_pulse.repeat(reverse: true));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  Future<void> _refresh({bool silent = false}) async {
    final gen = ++_fetchGen;
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      var place = widget.state.weatherPlace;
      if (place == null || place.fromIp) {
        place = await WeatherService.resolveIpPlace();
        await widget.state.setWeatherPlace(place);
      }
      final snap = await WeatherService.fetchCurrent(place);
      if (!mounted || gen != _fetchGen) return;
      setState(() {
        _snapshot = snap;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || gen != _fetchGen) return;
      setState(() {
        _error = e.toString().replaceFirst('Bad state: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _openPanel() async {
    final changed = await showWeatherPanel(context, state: widget.state);
    if (changed == true && mounted) {
      await _refresh();
    }
  }

  Widget _buildChipBody() {
    final snap = _snapshot;
    final unit = widget.state.weatherUnit;
    final iconSize = widget.compact ? 26.0 : 30.0;
    final fontSize = widget.compact ? 20.0 : 24.0;

    if (snap == null && _loading) {
      return SizedBox(
        width: iconSize,
        height: iconSize,
        child: CircularProgressIndicator(
          strokeWidth: 2.4,
          color: PrivetTheme.signal,
        ),
      );
    }
    if (snap == null) {
      return Icon(
        Icons.cloud_off_rounded,
        size: iconSize,
        color: PrivetTheme.mist,
      );
    }

    return AnimatedBuilder(
      animation: _breathe,
      builder: (context, _) {
        final t = _breathe.value;
        final signal = PrivetTheme.signal;
        final paper = PrivetTheme.paper;
        final iconColor = Color.lerp(paper, signal, 0.45 + 0.55 * t)!;
        final lift = 1.0 + 0.03 * math.sin(t * math.pi);

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Transform.scale(
              scale: lift,
              child: Icon(
                snap.condition.icon,
                size: iconSize,
                color: iconColor,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              snap.displayTemp(unit),
              style: TextStyle(
                color: paper,
                fontSize: fontSize,
                fontWeight: FontWeight.w800,
                height: 1,
                letterSpacing: -0.3,
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final snap = _snapshot;
    final unit = widget.state.weatherUnit;
    final tooltip = snap == null
        ? (_error ?? 'Weather')
        : 'Feels like ${snap.displayApparent(unit)}'
            ' · ${snap.condition.label}'
            ' · ${snap.place.label}';

    final chip = Tooltip(
      message: tooltip,
      child: RepaintBoundary(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: _openPanel,
            borderRadius: BorderRadius.circular(12),
            mouseCursor: SystemMouseCursors.click,
            hoverColor: PrivetTheme.signal.withValues(alpha: 0.08),
            splashColor: PrivetTheme.signal.withValues(alpha: 0.12),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: widget.compact ? 8 : 10,
                vertical: widget.compact ? 4 : 2,
              ),
              child: _buildChipBody(),
            ),
          ),
        ),
      ),
    );

    final brand = widget.brand;
    if (brand == null) {
      return widget.showWeather ? chip : const SizedBox.shrink();
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: brand,
          ),
        ),
        if (widget.showWeather) chip,
      ],
    );
  }
}
