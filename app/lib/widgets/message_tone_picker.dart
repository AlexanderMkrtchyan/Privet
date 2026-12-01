import 'package:flutter/material.dart';

import '../theme.dart';
import '../util/sounds.dart';
import '../util/sounds_catalog.dart';
import '../util/privet_sheet.dart';

/// Compact tone chooser — radio list + preview, not inline in Settings.
Future<void> showMessageTonePicker({
  required BuildContext context,
  required String selectedId,
  required Future<void> Function(String id) onSelect,
}) {
  return showPrivetSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: PrivetTheme.panel,
    showDragHandle: true,
    desktopMaxWidth: 420,
    builder: (ctx) {
      var current = resolveMessageSoundId(selectedId);
      return StatefulBuilder(
        builder: (ctx, setLocal) {
          return Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              8,
              16,
              16 + MediaQuery.paddingOf(ctx).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Message tone',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: PrivetTheme.paper,
                  ),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(ctx).height * 0.62,
                  ),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: messageSoundOptions.length,
                    itemBuilder: (context, index) {
                      final opt = messageSoundOptions[index];
                      final selected = current == opt.id;
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        selected: selected,
                        selectedTileColor:
                            PrivetTheme.signal.withValues(alpha: 0.08),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        leading: Icon(
                          selected
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_off_rounded,
                          size: 20,
                          color: selected
                              ? PrivetTheme.signal
                              : PrivetTheme.mist,
                        ),
                        title: Text(
                          opt.title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight:
                                selected ? FontWeight.w700 : FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          opt.subtitle,
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 11,
                          ),
                        ),
                        trailing: IconButton(
                          tooltip: 'Preview',
                          icon: const Icon(Icons.play_arrow_rounded, size: 22),
                          onPressed: () => previewMessageSound(opt.id),
                        ),
                        onTap: () async {
                          current = opt.id;
                          setLocal(() {});
                          previewMessageSound(opt.id);
                          await onSelect(opt.id);
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      );
    },
  );
}

/// One-row summary used inside Notifications settings.
class MessageToneSettingsRow extends StatelessWidget {
  const MessageToneSettingsRow({
    super.key,
    required this.selectedId,
    required this.enabled,
    required this.onSelect,
  });

  final String selectedId;
  final bool enabled;
  final Future<void> Function(String id) onSelect;

  @override
  Widget build(BuildContext context) {
    final opt = messageSoundOption(selectedId);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      enabled: enabled,
      title: const Text('Tone'),
      subtitle: Text(
        opt.title,
        style: TextStyle(color: PrivetTheme.mist, fontSize: 12),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Preview',
            onPressed: enabled
                ? () => previewMessageSound(opt.id)
                : null,
            icon: const Icon(Icons.play_arrow_rounded),
          ),
          Icon(Icons.chevron_right_rounded, color: PrivetTheme.mist),
        ],
      ),
      onTap: !enabled
          ? null
          : () {
              showMessageTonePicker(
                context: context,
                selectedId: selectedId,
                onSelect: onSelect,
              );
            },
    );
  }
}
