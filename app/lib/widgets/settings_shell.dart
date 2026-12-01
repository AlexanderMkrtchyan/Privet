import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../theme.dart';
import '../util/privet_sheet.dart';

enum SettingsCategory {
  profile,
  ai,
  notifications,
  composing,
  appearance,
  system,
}

extension SettingsCategoryX on SettingsCategory {
  String get label => switch (this) {
        SettingsCategory.profile => 'Profile',
        SettingsCategory.ai => 'Privet AI',
        SettingsCategory.notifications => 'Notifications',
        SettingsCategory.composing => 'Composing',
        SettingsCategory.appearance => 'Appearance',
        SettingsCategory.system => 'System',
      };

  IconData get icon => switch (this) {
        SettingsCategory.profile => Icons.person_outline_rounded,
        SettingsCategory.ai => Icons.auto_awesome_outlined,
        SettingsCategory.notifications => Icons.notifications_outlined,
        SettingsCategory.composing => Icons.edit_outlined,
        SettingsCategory.appearance => Icons.palette_outlined,
        SettingsCategory.system => Icons.tune_rounded,
      };
}

/// Desktop: left category rail + right pane.
/// Compact: short category list; [onOpenCategory] opens a nested sheet.
class SettingsShell extends StatelessWidget {
  const SettingsShell({
    super.key,
    required this.masterDetail,
    required this.category,
    required this.onSelectCategory,
    required this.pane,
    this.onOpenCategory,
    this.title = 'Settings',
  });

  final bool masterDetail;
  final SettingsCategory category;
  final ValueChanged<SettingsCategory> onSelectCategory;
  final Widget pane;

  /// Compact only: open nested sheet for a category instead of swapping pane.
  final ValueChanged<SettingsCategory>? onOpenCategory;
  final String title;

  static const categories = SettingsCategory.values;

  @override
  Widget build(BuildContext context) {
    if (!masterDetail) {
      return Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          bottom: MediaQuery.viewInsetsOf(context).bottom + 24,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                style: GoogleFonts.syne(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              for (final c in categories)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(c.icon, color: PrivetTheme.mist),
                  title: Text(c.label),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    color: PrivetTheme.mist,
                  ),
                  onTap: () {
                    onSelectCategory(c);
                    onOpenCategory?.call(c);
                  },
                ),
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.78,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 200,
            child: Material(
              color: PrivetTheme.panelElevated,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(10, 16, 10, 16),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                    child: Text(
                      title,
                      style: GoogleFonts.syne(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  for (final c in categories)
                    _RailTile(
                      label: c.label,
                      icon: c.icon,
                      selected: category == c,
                      onTap: () => onSelectCategory(c),
                    ),
                ],
              ),
            ),
          ),
          VerticalDivider(width: 1, color: PrivetTheme.line),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 160),
                child: KeyedSubtree(
                  key: ValueKey(category),
                  child: SingleChildScrollView(child: pane),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RailTile extends StatelessWidget {
  const _RailTile({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: selected
            ? PrivetTheme.signal.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 18,
                  color: selected ? PrivetTheme.signal : PrivetTheme.mist,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? PrivetTheme.paper : PrivetTheme.mist,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens a nested sheet with one settings section (compact / Android).
Future<void> showSettingsCategorySheet({
  required BuildContext context,
  required SettingsCategory category,
  required WidgetBuilder builder,
}) {
  return showPrivetSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: PrivetTheme.panel,
    showDragHandle: true,
    desktopMaxWidth: 480,
    builder: (ctx) {
      return Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          bottom: MediaQuery.viewInsetsOf(ctx).bottom + 24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              category.label,
              textAlign: TextAlign.center,
              style: GoogleFonts.syne(
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.7,
              ),
              child: SingleChildScrollView(
                child: builder(ctx),
              ),
            ),
          ],
        ),
      );
    },
  );
}
