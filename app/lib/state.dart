import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Brightness, Color, Offset, PlatformDispatcher, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/scheduler.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'api/client.dart';
import 'api/realtime.dart';
import 'models.dart';
import 'remote_control/control_channel.dart';
import 'remote_control/protocol.dart';
import 'theme.dart';
import 'util/agent_debug_log.dart';
import 'util/ai_turn.dart';
import 'util/display_capture.dart';
import 'util/display_rate.dart';
import 'util/emoticon_expand.dart';
import 'util/english_trainer.dart';
import 'util/custom_shortcodes.dart';
import 'util/chat_wallpaper.dart';
import 'util/chat_wallpaper_store.dart';
import 'util/gpu_capability.dart';
import 'util/greeting_style.dart';
import 'util/greeting_pools.dart';
import 'util/local_stt.dart';
import 'util/low_resource.dart';
import 'util/mobile_push.dart';
import 'util/mobile_push_io.dart'
    show decodeNotificationPayload, encodeNotificationPayload;
import 'util/mobile_push_notifications.dart';
import 'util/page_title.dart';
import 'util/page_uri.dart';
import 'util/media_ui_wake.dart';
import 'util/remote_input.dart';
import 'util/rich_text_markup.dart';
import 'util/server_time.dart';
import 'util/sounds.dart';
import 'util/sounds_catalog.dart';
import 'util/throttle.dart';
import 'util/ui_overlay_pause.dart';
import 'util/recv_media_stream.dart';
import 'util/remote_call_audio.dart';
import 'util/webrtc_safe.dart';
import 'util/desktop_call_window.dart';
import 'util/desktop_launcher_badge.dart';
import 'util/desktop_tray.dart';
import 'util/android_realtime_service.dart';
import 'util/composer_media_attach.dart';
import 'util/copy_image.dart';
import 'util/incoming_call_android.dart';
import 'util/clipboard_files.dart';
import 'util/media_cache.dart';
import 'util/media_kind.dart';
import 'util/media_transfer_progress.dart';
import 'util/media_upload.dart';
import 'util/message_entrance_style.dart';
import 'util/mobile_app_lifecycle.dart';
import 'util/video_cache.dart';
import 'util/shared_intent.dart';
import 'util/web_notifications.dart';
import 'util/weather.dart';
import 'util/home_news.dart';

/// How Privet AI replies are delivered once the user enables AI.
enum AiUsageScope {
  /// # answers stay private (local-only bubbles).
  onlyMe,

  /// # question and answer are posted into the chat for everyone.
  shared,
}

extension AiUsageScopeX on AiUsageScope {
  String get storageValue => name;

  static AiUsageScope fromStorage(String? raw) {
    switch (raw) {
      case 'shared':
        return AiUsageScope.shared;
      // Legacy values from an earlier settings layout.
      case 'direct':
      case 'group':
      case 'onlyMe':
      default:
        return AiUsageScope.onlyMe;
    }
  }

  String get label => switch (this) {
    AiUsageScope.onlyMe => 'Only me',
    AiUsageScope.shared => 'Share with chat',
  };

  String get hint => switch (this) {
    AiUsageScope.onlyMe =>
      'Your # questions and answers stay private — only you see them.',
    AiUsageScope.shared =>
      'Your # question and the AI answer are posted for everyone in the chat.',
  };
}

class CallSession extends ChangeNotifier {
  CallSession({
    required this.rt,
    required this.api,
    required this.selfId,
    required this.call,
    required this.peer,
    required this.isCaller,
    this.preparedDisplay,
    this.preparedLocal,
    this.wantLocalVideo = true,
  });

  final RealtimeClient rt;
  final ApiClient api;
  final String selfId;
  final CallInfo call;
  final PrivetUser peer;
  final bool isCaller;

  /// Screen stream captured during the Share click (Firefox transient activation).
  final MediaStream? preparedDisplay;

  /// Mic/camera stream acquired before accept (avoids hangup-on-Allow race).
  final MediaStream? preparedLocal;

  /// Whether this side intends to send camera (video invites can be answered audio-only).
  /// Mutable: audio-only answer starts false; [retryCamera] flips it true.
  bool wantLocalVideo;

  final localRenderer = RTCVideoRenderer();
  final remoteRenderer = RTCVideoRenderer();

  RTCPeerConnection? _pc;
  MediaStream? _local;
  MediaStream? _display;

  /// Video-only wrapper for local screen preview (not the capture stream).
  MediaStream? _localPreview;
  String? _displaySourceId;

  /// Set by [disposeSession] so a hangup racing [init] cannot leave live tracks.
  bool _disposed = false;

  /// Kept across stop/replace so we can find the video m-line after track=null.
  RTCRtpSender? _videoSender;

  /// Stable id for the video m-line. On web, [getTransceivers] rewraps every
  /// sender/transceiver in a brand-new Dart object on each call, so neither
  /// `identical(sender, _videoSender)` nor a null `sender.track` (right after
  /// a stop) can relocate it — that silently broke "share again after the
  /// other side stopped". The SDP mid never changes once negotiated, so it's
  /// the only reliable handle across stop/replace/take-over cycles.
  String? _videoMid;

  /// Camera track saved before mid-call screen share so stop can restore it.
  MediaStreamTrack? _savedCamTrack;

  /// True while our own createOffer/setLocalDescription is in flight — used
  /// to detect offer collisions (perfect negotiation). Without this, both
  /// peers behaved "polite" (always rolled back + accepted the incoming
  /// offer), so a race where both sides renegotiate at once (e.g. the peer
  /// takes over screen share right as we start our own change) left BOTH
  /// sides waiting for an answer to an offer they had already rolled back —
  /// the answer's `setRemoteDescription` then throws in "stable" state and
  /// the connection never finishes renegotiating. That looked exactly like
  /// "the other person can't share after I stop", since sharing again is the
  /// most common way to trigger a same-moment renegotiation on both sides.
  bool _makingOffer = false;

  /// Perfect-negotiation tie-breaker: exactly one side must yield on a
  /// collision. The caller/callee split is already stable and known
  /// identically by both peers, so reuse it instead of inventing new state.
  bool get _polite => !isCaller;
  bool micOn = true;
  bool camOn = true;

  /// Front camera in use — self-view is mirrored. Toggled by [flipCamera].
  bool camMirrored = true;
  bool _switchingCamera = false;

  /// True while a front/back switch is in flight (disable the button).
  bool get cameraSwitching => _switchingCamera;

  /// Front/back flip exists only on native mobile capturers. Web and desktop
  /// pick cameras by device id instead, and screen shares have no camera.
  bool get canFlipCamera =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS) &&
      hasCamTrack &&
      camOn &&
      !sharingScreen &&
      !isScreenCall;

  bool sharingScreen = false;

  /// True after this side has shared at least once (detect local stop vs waiting).
  bool everSharedLocally = false;
  bool ready = false;
  bool remoteHasVideo = false;
  Timer? _remoteVideoMuteTimer;

  /// Remote screen/video track ended — clear frozen last frame in the UI.
  bool remoteShareStopped = false;

  /// Peer is actively sending a display surface (one-way screen share).
  bool peerSharingScreen = false;

  /// Peer advertised that their share can accept remote input (native host).
  bool peerShareControllable = false;

  /// Capability metadata from the peer's last `call.share_started`.
  String peerShareControlPlatform = '';
  String peerShareControlBackend = '';
  String peerShareControlDetail = '';
  String? error;

  /// Signaling that arrived before [init] finished (common on screen share).
  Map<String, dynamic>? _pendingOffer;
  Map<String, dynamic>? _pendingAnswer;
  final List<Map<String, dynamic>> _pendingIce = [];
  bool _remoteDescriptionSet = false;

  RemoteControlChannel? remoteControl;

  String get peerId => peer.id;

  bool get remoteControlActive => remoteControl?.state.isGranted == true;
  bool get remoteControlIncomingRequest =>
      remoteControl?.incomingRequest == true;
  bool get canRequestRemoteControl {
    final rc = remoteControl;
    if (rc == null) return false;
    if (!rc.canRequestControl) return false;
    // Only the viewer requests control — never the person already sharing.
    if (sharingScreen) return false;
    if (!peerSharingScreen || remoteShareStopped) return false;
    // Peer must be a native host that can inject OS input.
    return peerShareControllable;
  }

  /// Why the Control button is inactive (for tooltips).
  String? get remoteControlBlockedReason {
    if (remoteControlActive || isRemoteHost) return null;
    if (remoteControl?.state.auth == RemoteControlAuth.requested &&
        remoteControl?.state.role == RemoteControlRole.controller) {
      return null;
    }
    if (sharingScreen) {
      return remoteInputCapability?.canInject == true
          ? 'You are sharing. Wait for the other person to tap Control, then Allow.'
          : 'Stop sharing here. The Ubuntu/Windows app should share, then you tap Control.';
    }
    if (!peerSharingScreen || remoteShareStopped) {
      return 'Wait until the other person shares their screen from the desktop app.';
    }
    if (!peerShareControllable) {
      return remoteControlUnavailableReason(
        peerShareControllable: false,
        peerPlatform: peerShareControlPlatform,
        peerDetail: peerShareControlDetail,
      );
    }
    return null;
  }

  bool get isRemoteController => remoteControl?.state.isController == true;
  bool get isRemoteHost => remoteControl?.state.isHost == true;
  bool get isRemoteHostPending =>
      remoteControlIncomingRequest && isSharingLocally;
  RemoteInputCapability? get remoteInputCapability => remoteControl?.capability;
  String? get remoteControlError => remoteControl?.error;

  bool get hasMicTrack => _local?.getAudioTracks().isNotEmpty == true;
  bool get hasCamTrack => _local?.getVideoTracks().isNotEmpty == true;
  bool get isScreenCall => call.mode == 'screen';
  bool get isControlCall => call.mode == 'control';

  /// Screen share or dedicated remote-control session (display-first stage).
  bool get isScreenLike => isScreenCall || isControlCall;

  /// True when this side is the one sending a display surface.
  bool get isSharingLocally => sharingScreen;

  /// True when nobody is sharing and the last share just ended — show the
  /// peer avatar + "Share stopped" placeholder (not a frozen/black frame).
  bool get showShareStopped =>
      !sharingScreen &&
      !peerSharingScreen &&
      !remoteHasVideo &&
      remoteShareStopped;

  /// Share button: unlocked after peer stop even if a mute/unmute race left
  /// [peerSharingScreen] stuck true (that regression blocked take-over).
  bool get canStartScreenShare =>
      !isControlCall && (!peerSharingScreen || remoteShareStopped);

  /// Video/control call where we wanted a camera but have none yet (denied /
  /// busy / answered audio-only / joined without A/V). Tapping the camera
  /// button calls [retryCamera].
  bool get cameraPending =>
      (call.mode == 'video' || isControlCall) && !sharingScreen && !hasCamTrack;

  /// Intentionally joined without camera (can still enable later).
  bool get joinedAudioOnly =>
      (call.mode == 'video' || isControlCall) &&
      !wantLocalVideo &&
      !hasCamTrack;

  Future<void> init() async {
    if (_disposed) return;
    await localRenderer.initialize();
    await remoteRenderer.initialize();
    if (_disposed) {
      await _releaseRenderers();
      return;
    }

    final ice = await api.iceServers();
    if (_disposed) {
      await _releaseRenderers();
      return;
    }
    _pc = await createPeerConnection({
      'iceServers': ice.isEmpty
          ? [
              {'urls': 'stun:stun.l.google.com:19302'},
            ]
          : ice,
      'sdpSemantics': 'unified-plan',
    });
    if (_disposed) {
      await _releasePeerConnection();
      await _releaseRenderers();
      return;
    }

    _pc!.onIceCandidate = (c) {
      if (_disposed || c.candidate == null) return;
      rt.sendIce(callId: call.id, toUserId: peerId, candidate: c.toMap());
    };
    _pc!.onTrack = (event) {
      if (_disposed) return;
      _attachRemoteTrack(event);
    };

    remoteControl = RemoteControlChannel(
      rt: rt,
      callId: call.id,
      selfId: selfId,
      peerId: peerId,
      isCaller: isCaller,
      notify: notifyListeners,
      isSharingLocally: () => sharingScreen,
      peerSharingScreen: () => peerSharingScreen && !remoteShareStopped,
      onQualityRequested: applyRemoteControlQuality,
      onSwitchDisplay: switchRemoteControlDisplay,
      listDisplays: _listRemoteControlDisplays,
    );
    await remoteControl!.attach(_pc!);

    final isScreen = call.mode == 'screen';
    final isControl = call.mode == 'control';
    // Asymmetric: video-mode invite can still join send-audio / recv-video only.
    final withCamera = call.mode == 'video' && wantLocalVideo;

    if (isControl) {
      // Dedicated remote control: no A/V until the user enables mic/cam.
      // Host (callee) shares display + auto-grants; controller (caller) watches.
      micOn = false;
      camOn = false;
      _local = null;
      localRenderer.srcObject = null;

      if (!isCaller) {
        // Host: prepared display from Allow + picker.
        await _attachPreparedDisplayShare(
          preparedDisplay,
          autoGrantControl: true,
        );
      } else {
        // Controller: recv-only so the host can send screen (and either side
        // can add mic/cam later via renegotiation).
        await _pc!.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
        await _pc!.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
      }
    } else if (isScreen) {
      // Screen share must work with zero mic/camera hardware.
      // Do NOT call getUserMedia first — on Firefox it can end the display
      // capture stream and/or hang the call when no device exists.
      micOn = false;
      _local = null;

      if (isCaller) {
        await _attachPreparedDisplayShare(preparedDisplay);
      } else {
        // Callee: no local media required. Offer creates recv video m-line.
        localRenderer.srcObject = null;
      }
    } else {
      // Prefer stream acquired during Accept (before signaling) so the
      // permission dialog cannot race a half-started call into hangup.
      if (preparedLocal != null) {
        _local = preparedLocal;
      } else {
        _local = await _acquireUserMedia(withCamera: withCamera);
      }
      if (_disposed) {
        await _releaseStream(_local);
        _local = null;
        return;
      }
      // Keep tracks live — some browsers leave them disabled after Allow.
      for (final track in _local!.getTracks()) {
        track.enabled = true;
      }
      // Reflect what we actually got, not what the call mode asked for —
      // camera may have failed (denied/not found/busy) while mic succeeded.
      camOn = withCamera && _local!.getVideoTracks().isNotEmpty;
      localRenderer.srcObject = _local;
      // Local preview must not echo; never disable the shared capture track.
      unawaited(muteLocalRenderer(localRenderer));
      for (final track in _local!.getTracks()) {
        final sender = await _pc!.addTrack(track, _local!);
        if (track.kind == 'video') _videoSender = sender;
      }
      // Audio-only on a video invite: still open a recv-only video m-line so
      // the peer's camera can arrive without requiring us to send one.
      // Only the caller adds it here — the callee attaches to the offer's
      // video m-line in setRemoteDescription (pre-adding would duplicate).
      if (call.mode == 'video' && !hasCamTrack && isCaller) {
        await _pc!.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
      }
      // Audio calls still need a video m-line so mid-call screen share works
      // on both sides without fighting a brand-new transceiver each time.
      if (call.mode == 'audio' && isCaller) {
        await _pc!.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
      }
    }

    if (_disposed) {
      // Hangup won the race after we attached media — release leftovers.
      await _releaseDisplayCapture(announce: false);
      await _releaseStream(_local);
      _local = null;
      await _releasePeerConnection();
      await _releaseRenderers();
      return;
    }

    ready = true;
    notifyListeners();

    // Apply any offer/answer/ICE that arrived while getUserMedia / picker ran.
    await _flushPendingSignaling();

    if (_disposed) return;

    if (isCaller) {
      await _sendOffer();
    }
  }

  /// Attach a display capture as the outbound video track (screen / control host).
  Future<void> _attachPreparedDisplayShare(
    MediaStream? prepared, {
    bool autoGrantControl = false,
  }) async {
    if (_disposed) {
      await _releaseStream(prepared);
      return;
    }
    late final MediaStream display;
    if (prepared != null) {
      display = prepared;
    } else {
      // Fallback (e.g. mid-call toggle) — may fail on Firefox without a click.
      try {
        display = await captureDisplayMedia();
      } catch (e) {
        throw StateError(
          'Screen share unavailable (start from the Share button click). ($e)',
        );
      }
    }
    if (_disposed) {
      await _releaseStream(display);
      return;
    }
    await stripDisplayAudioTracks(display);
    final videoTracks = display.getVideoTracks();
    if (videoTracks.isEmpty) {
      throw StateError(
        'Screen capture ended before the call connected. Click Share again.',
      );
    }
    final screenTrack = videoTracks.first;
    screenTrack.enabled = true;

    // Recv-only audio so the peer can still send mic if they have one.
    await _pc!.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );
    // Send screen via addTrack — simplest unified-plan path on web.
    _videoSender = await _pc!.addTrack(screenTrack, display);
    _display = display;
    _displaySourceId = lastDesktopCaptureSourceId;
    sharingScreen = true;
    everSharedLocally = true;
    // Never mirror the capture into our own UI. Also suppress stale peer
    // frames from a previous share on this call.
    _purgeStaleRemoteVideo(markStopped: true);
    try {
      localRenderer.srcObject = null;
    } catch (_) {}
    await _clearLocalPreview();
    _scheduleRendererRebind();
    screenTrack.onEnded = () {
      if (_disposed) return;
      _stopScreenShare();
    };
    await _announceShareStarted();
    final settings = screenTrack.getSettings();
    final gw = (settings['width'] as num?)?.toInt();
    final gh = (settings['height'] as num?)?.toInt();
    if (gw != null && gh != null) {
      await remoteControl?.updateLocalGeometry(gw, gh);
    }
    await applyRemoteControlQuality(
      remoteControl?.quality ?? RemoteControlQuality.balanced,
    );
    await remoteControl?.publishDisplaysNow(activeId: _displaySourceId);
    if (autoGrantControl) {
      // Dedicated control invite: grant immediately (no second Allow).
      await remoteControl?.grantControl();
    }
  }

  /// Soft constraints + retries — strict facingMode/resolution often throws
  /// after the browser permission dialog even when the user clicked Allow
  /// (especially right after a permission-probe getUserMedia that stopped tracks).
  Future<MediaStream> _acquireUserMedia({required bool withCamera}) async {
    final attempts = <Map<String, dynamic>>[
      {'audio': true, 'video': withCamera},
      if (withCamera)
        {
          'audio': true,
          'video': {'facingMode': 'user'},
        },
      if (withCamera) {'audio': true, 'video': true},
    ];
    Object? lastError;
    for (var i = 0; i < attempts.length; i++) {
      try {
        if (i > 0) {
          await Future<void>.delayed(Duration(milliseconds: 180 * i));
        }
        return await navigator.mediaDevices.getUserMedia(attempts[i]);
      } catch (e) {
        lastError = e;
      }
    }
    if (withCamera) {
      // A single physical webcam can only be held by one app/browser at a
      // time (Linux V4L2 exclusivity) — try any other listed camera first.
      final alt = await _tryAlternateCamera();
      if (alt != null) return alt;
      // Still busy — join with audio only rather than failing the call.
      // The camera can be retried later from the call screen.
      try {
        return await navigator.mediaDevices.getUserMedia({
          'audio': true,
          'video': false,
        });
      } catch (_) {}
    }
    throw lastError ?? StateError('Could not open microphone/camera');
  }

  /// Try every other listed camera device — the default one may be held
  /// exclusively by another app or browser tab.
  Future<MediaStream?> _tryAlternateCamera({bool audio = true}) async {
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      final cams = devices.where((d) => d.kind == 'videoinput').toList();
      for (final cam in cams) {
        if (cam.deviceId.isEmpty) continue;
        try {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          return await navigator.mediaDevices.getUserMedia({
            'audio': audio,
            'video': {'deviceId': cam.deviceId},
          });
        } catch (_) {}
      }
    } catch (_) {}
    return null;
  }

  Future<void> _flushPendingSignaling() async {
    final offer = _pendingOffer;
    _pendingOffer = null;
    if (offer != null) {
      await handleRemoteOffer(offer);
    }
    final answer = _pendingAnswer;
    _pendingAnswer = null;
    if (answer != null) {
      await handleRemoteAnswer(answer);
    }
    await _flushPendingIce();
  }

  Future<void> _flushPendingIce() async {
    if (!_remoteDescriptionSet || _pc == null) return;
    final ice = List<Map<String, dynamic>>.from(_pendingIce);
    _pendingIce.clear();
    for (final c in ice) {
      await _addIceCandidate(c);
    }
  }

  /// Browsers often fire onTrack with an empty [streams] list under unified-plan.
  Future<void> _attachRemoteTrack(RTCTrackEvent event) async {
    if (_disposed) return;
    try {
      event.track.enabled = true;

      MediaStream stream;
      if (event.streams.isNotEmpty) {
        stream = event.streams.first;
      } else {
        stream = await createRecvMediaStream('remote-${event.track.id}');
        if (_disposed) {
          await _releaseStream(stream);
          return;
        }
        try {
          await stream.addTrack(event.track);
        } catch (_) {
          if (event.track.kind == 'video') {
            await _tryBindRemoteVideoTrack(
              event.track,
              remoteRenderer.srcObject,
            );
          }
          return;
        }
      }
      if (_disposed) return;

      if (event.track.kind == 'video') {
        if (_blockStaleRemoteVideo) return;
        await _bindRemoteVideoStream(event.track, stream);
        return;
      }

      if (event.track.kind == 'audio') {
        event.track.enabled = true;
        final current = remoteRenderer.srcObject;
        var target = stream;
        if (current != null) {
          final already = current.getAudioTracks().any(
            (t) => t.id == event.track.id,
          );
          if (!already) {
            try {
              await current.addTrack(event.track);
            } catch (_) {
              // Native registry miss — keep Dart-side so UI state stays coherent;
              // WebRTC still plays remote audio via the audio device module.
              try {
                await current.addTrack(event.track, addToNative: false);
              } catch (_) {}
            }
          }
          target = current;
        }
        if (_disposed) return;
        // Web: HTMLAudioElement is built inside the srcObject setter — addTrack
        // alone leaves desktop browsers silent. Native: null↔set thrash
        // re-registers Flutter textures and janks Linux/NVIDIA after calls.
        if (kIsWeb) {
          remoteRenderer.srcObject = null;
          remoteRenderer.srcObject = target;
        } else if (!identical(remoteRenderer.srcObject, target)) {
          remoteRenderer.srcObject = target;
        }
        event.track.onUnMute = () {
          if (_disposed) return;
          unawaited(
            ensureRemoteCallAudioPlaying(remoteRenderer: remoteRenderer),
          );
        };
        await ensureRemoteCallAudioPlaying(remoteRenderer: remoteRenderer);
        if (!_disposed) notifyListeners();
      }
    } catch (e) {
      if (_disposed) return;
      error = 'Remote media error: $e';
      notifyListeners();
    }
  }

  /// Attach an incoming remote video [track] (wrapped in [stream]) to the
  /// renderer and wire up its mute/unmute/ended handlers. Shared by [onTrack]
  /// and the renegotiation safety net [_bindReceivingVideoTracks].
  Future<void> _bindRemoteVideoStream(
    MediaStreamTrack track,
    MediaStream stream,
  ) async {
    if (_disposed) return;
    if (_blockStaleRemoteVideo) return;
    _remoteVideoMuteTimer?.cancel();
    track.enabled = true;
    // Muted leftover after peer stop must not resurrect the presenter lock
    // or wipe [remoteShareStopped] — that blocked the other person sharing.
    final staleMuted = track.muted == true && remoteShareStopped;
    if (!staleMuted) {
      final current = remoteRenderer.srcObject;
      if (current != null) {
        for (final audio in current.getAudioTracks()) {
          final already = stream.getAudioTracks().any((t) => t.id == audio.id);
          if (!already) {
            await stream.addTrack(audio);
          }
        }
      }
      if (_disposed) return;
      remoteRenderer.srcObject = stream;
      remoteHasVideo = true;
      // Force unmute/play after video bind — desktop browsers otherwise stay silent.
      if (stream.getAudioTracks().isNotEmpty) {
        unawaited(ensureRemoteCallAudioPlaying(remoteRenderer: remoteRenderer));
      }
      // Only dedicated screen/control calls treat any remote video as "peer sharing".
      // Mid-call share on video/audio is gated by call.share_started — marking
      // every camera track as a share locked the receiver's Share button.
      if (call.mode == 'screen' || call.mode == 'control') {
        remoteShareStopped = false;
        if (!sharingScreen) {
          peerSharingScreen = true;
        }
      } else if (peerSharingScreen) {
        remoteShareStopped = false;
      }
    }
    // Remember the video m-line so we can flip recv→send when taking over.
    if (_videoSender == null && _pc != null) {
      try {
        final list = await _pc!.getTransceivers();
        for (final t in list) {
          if (t.stoped) continue;
          if (t.receiver.track?.id == track.id) {
            _videoSender = t.sender;
            // Cache the mid now, while the receiver track still makes it
            // unambiguous — this is what lets us take over/reclaim the
            // m-line later even after both sides have gone quiet.
            try {
              _videoMid = t.mid;
            } catch (_) {}
            break;
          }
        }
      } catch (_) {}
    }
    if (_disposed) return;
    track.onEnded = () {
      if (_disposed) return;
      _remoteVideoMuteTimer?.cancel();
      _onRemoteVideoEnded(track);
    };
    // replaceTrack commonly emits a short mute while switching camera→screen.
    // Treat only a sustained mute as ended; otherwise clearing srcObject here
    // leaves mobile/PWA renderers permanently white.
    track.onMute = () {
      if (_disposed) return;
      if (call.mode == 'screen' ||
          call.mode == 'control' ||
          peerSharingScreen) {
        _remoteVideoMuteTimer?.cancel();
        _remoteVideoMuteTimer = Timer(const Duration(milliseconds: 900), () {
          if (_disposed) return;
          if (track.muted == true && !remoteShareStopped) {
            _onRemoteVideoEnded(track);
          }
        });
      }
    };
    track.onUnMute = () {
      if (_disposed) return;
      _remoteVideoMuteTimer?.cancel();
      // Ignore unmute after share stop / while we are presenting.
      if (_blockStaleRemoteVideo) return;
      remoteHasVideo = true;
      _scheduleRendererRebind();
      notifyListeners();
    };
    notifyListeners();
  }

  /// After [call.share_started], the peer's SDP may land slightly later (or
  /// [onTrack] may never re-fire on a reused m-line). Retry the receiving
  /// bind a few times so the Ubuntu viewer actually paints the share.
  Future<void> _recoverIncomingShareVideo() async {
    for (final ms in [0, 150, 400, 900, 1800]) {
      if (ms > 0) {
        await Future<void>.delayed(Duration(milliseconds: ms));
      }
      if (_disposed || remoteShareStopped || !peerSharingScreen) return;
      await _bindReceivingVideoTracks();
      if (remoteHasVideo) {
        _scheduleRendererRebind();
        return;
      }
    }
  }

  /// Peer advertised a new screen share — unlock UI and (re)bind remote video.
  void onPeerShareStarted({
    required bool controllable,
    String controlPlatform = '',
    String controlBackend = '',
    String controlDetail = '',
  }) {
    if (_disposed) return;
    remoteShareStopped = false;
    peerSharingScreen = true;
    peerShareControllable = controllable;
    peerShareControlPlatform = controlPlatform;
    peerShareControlBackend = controlBackend;
    peerShareControlDetail = controlDetail;
    notifyListeners();
    // Never null↔set textures here on Linux — that path crashed mid-handoff.
    // Bind (with retries) is what makes the share visible on native.
    unawaited(_recoverIncomingShareVideo());
    if (kIsWeb) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (_disposed) return;
        rebindRenderers();
        wakeUiAfterMediaDialog();
      });
    } else {
      wakeUiAfterMediaDialog();
    }
  }

  /// Safety net for the screen-share handoff. When the callee takes over
  /// sharing back to the original caller, the caller reuses its old
  /// (previously send-only) transceiver and merely flips it to receiving.
  /// Some engines (notably Chrome via the web wrapper) do NOT re-fire
  /// [onTrack] for that direction change, so the caller would bind nothing and
  /// the peer's new share never appears — exactly the "A can't see B's screen
  /// after B takes over" bug. After every renegotiation, scan the receiving
  /// video transceivers and surface any incoming track [onTrack] missed.
  ///
  /// Same class of bug for "answer audio-only, peer enables camera later":
  /// we stay [SendOnly] until renegotiation, [getCurrentDirection] can lag,
  /// and [onTrack] often never re-fires — so also honor pending [getDirection]
  /// and arm unmute watchers on still-SendOnly receivers.
  Future<void> _bindReceivingVideoTracks() async {
    if (_disposed || _pc == null) return;
    // While we present, or after peer stop without a new share_started, never
    // rebind leftover receiver tracks — that painted their last frame again
    // when we later stopped our own share.
    if (_blockStaleRemoteVideo) return;
    var bound = false;
    try {
      final list = await _pc!.getTransceivers();
      if (_disposed) return;
      for (final t in list) {
        if (_disposed) return;
        if (t.stoped) continue;
        TransceiverDirection? currentDir;
        TransceiverDirection? desiredDir;
        try {
          currentDir = await t.getCurrentDirection();
        } catch (_) {}
        try {
          desiredDir = await t.getDirection();
        } catch (_) {}
        final track = t.receiver.track;
        if (track == null || track.kind != 'video') continue;
        final receiving =
            currentDir == TransceiverDirection.RecvOnly ||
            currentDir == TransceiverDirection.SendRecv ||
            desiredDir == TransceiverDirection.RecvOnly ||
            desiredDir == TransceiverDirection.SendRecv;
        final current = remoteRenderer.srcObject;
        final already =
            current != null &&
            current.getVideoTracks().any((v) => v.id == track.id);
        if (!receiving) {
          // Native often leaves an already-unmuted receiver track on SendOnly;
          // onUnMute will never fire — also watch mute→unmute and frame path.
          _armReceiverUnmuteBind(track);
          continue;
        }
        // Never resurrect a share the peer explicitly stopped.
        if (remoteShareStopped && track.muted == true) {
          _armReceiverUnmuteBind(track);
          continue;
        }
        // Dart MediaStream.addTrack appends locally BEFORE the native call.
        // A failed MediaStreamAddTrack leaves a zombie "already" entry with no
        // GPU frames — drop it and retry a real native bind.
        if (already && !remoteHasVideo && current != null) {
          try {
            await current.removeTrack(track, removeFromNative: false);
          } catch (_) {}
        } else if (already) {
          if (!remoteHasVideo) {
            remoteHasVideo = true;
            bound = true;
            notifyListeners();
          }
          continue;
        }
        final ok = await _tryBindRemoteVideoTrack(
          track,
          remoteRenderer.srcObject,
        );
        if (ok) bound = true;
      }
    } catch (_) {}
    if (bound && !_disposed) {
      // Web reuses one <video> element per renderer; a fresh bind can leave a
      // frozen frame until srcObject is rebound after the frame is laid out.
      // Native texture rebind is expensive — only needed on web DOM remounts.
      if (kIsWeb) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!_disposed) rebindRenderers();
        });
      }
    }
  }

  /// Attach a receiver video track to [remoteRenderer]. Native addTrack can
  /// throw when the track is already owned by an internal stream — fall back
  /// to merging into the existing remote stream.
  Future<bool> _tryBindRemoteVideoTrack(
    MediaStreamTrack track,
    MediaStream? current,
  ) async {
    // Warm Linux flutter_webrtc's track cache (GetTransceivers) before
    // mediaStreamAddTrack — otherwise MediaTrackForId returns null / crashed.
    if (!kIsWeb && _pc != null) {
      try {
        await _pc!.getTransceivers();
      } catch (_) {}
    }

    Future<void> scrubZombie(MediaStream stream) async {
      try {
        if (stream.getVideoTracks().any((v) => v.id == track.id)) {
          await stream.removeTrack(track, removeFromNative: false);
        }
      } catch (_) {}
    }

    // Prefer the existing remote stream so web keeps a non-"local" ownerTag.
    // createLocalMediaStream tags ownerTag=local → HTMLAudioElement muted.
    if (current != null) {
      try {
        await scrubZombie(current);
        if (!current.getVideoTracks().any((v) => v.id == track.id)) {
          await current.addTrack(track);
        }
        await _bindRemoteVideoStream(track, current);
        return true;
      } catch (_) {}
    }
    try {
      final wrapper = await createRecvMediaStream('recv-${track.id}');
      await wrapper.addTrack(track);
      await _bindRemoteVideoStream(track, wrapper);
      return true;
    } catch (_) {}
    try {
      final wrapper = await createRecvMediaStream('recv-fb-${track.id}');
      await wrapper.addTrack(track);
      remoteRenderer.srcObject = wrapper;
      remoteHasVideo = true;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// When a previously send-only m-line starts receiving, [onTrack] may not
  /// re-fire; the receiver track simply unmutes. Re-run the bind scan then.
  void _armReceiverUnmuteBind(MediaStreamTrack track) {
    if (_disposed || track.kind != 'video') return;
    track.onUnMute = () {
      if (_disposed || _blockStaleRemoteVideo) return;
      unawaited(_bindReceivingVideoTracks());
    };
    // Some engines report the placeholder receiver as already unmuted while
    // still SendOnly — also re-scan when mute clears after being muted.
    track.onMute = () {
      if (_disposed) return;
      track.onUnMute = () {
        if (_disposed || _blockStaleRemoteVideo) return;
        unawaited(_bindReceivingVideoTracks());
      };
    };
  }

  Future<void> handleRemoteOffer(Map<String, dynamic> sdp) async {
    if (!ready || _pc == null) {
      _pendingOffer = sdp;
      return;
    }
    try {
      // Perfect negotiation: a collision is us mid-offer (or already having
      // sent one) while the peer's offer lands at the same time — e.g. peer
      // takes over screen share right as we start our own track change.
      // Only ONE side may yield or both offers die and their answers throw
      // on an already-stable connection (that's what silently broke "share
      // again after the peer stops" whenever both sides raced). The
      // caller/callee split is a stable, mutually-known tie-breaker: the
      // callee is polite (rolls back + accepts), the caller is impolite
      // (ignores the colliding offer and keeps its own in flight).
      final collision =
          _makingOffer ||
          _pc!.signalingState != RTCSignalingState.RTCSignalingStateStable;
      if (collision && !_polite) {
        // Impolite: drop the peer's offer. Our own offer will get answered
        // once the peer (polite) receives it and yields.
        return;
      }
      if (collision) {
        try {
          await _pc!.setLocalDescription(RTCSessionDescription('', 'rollback'));
        } catch (_) {
          // Some browsers (e.g. older Firefox) lack rollback — fall through.
        }
      }
      await _pc!.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
      );
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      // Don't rely on the browser's implicit "no local track → recvonly"
      // default for the auto-created video transceiver — some engines still
      // answer sendrecv, which would light up our camera on an audio-only
      // answer to a video invite. Force recvonly explicitly whenever we
      // don't intend to send our own camera.
      // Only force recvonly while we still have no camera to send. After
      // [retryCamera], wantLocalVideo/hasCamTrack are true — forcing RecvOnly
      // here would silently kill the just-enabled outbound video on the next
      // remote offer (collision rollback, peer renegotiation, etc.).
      if (call.mode == 'video' && !wantLocalVideo && !hasCamTrack) {
        final videoT = await _videoTransceiver();
        if (videoT != null) {
          try {
            await videoT.setDirection(TransceiverDirection.RecvOnly);
          } catch (_) {}
        }
      }
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      rt.sendAnswer(callId: call.id, toUserId: peerId, sdp: answer.toMap());
      // onTrack may not re-fire when a reused m-line flips to receiving
      // (screen-share take-over) — bind any incoming video it missed.
      await _bindReceivingVideoTracks();
      _scheduleRendererRebind();
      // Receiver tracks from a SendOnly→SendRecv upgrade are often not
      // readable until after the answer is fully applied on both sides.
      SchedulerBinding.instance.addPostFrameCallback((_) {
        unawaited(_bindReceivingVideoTracks());
      });
      // We rolled back our own offer above — whatever local track/direction
      // change it was carrying (e.g. our own take-over) is still applied to
      // the senders but was never actually sent to the peer. Re-offer now
      // that we're back in "stable" so it isn't silently dropped.
      if (collision) {
        await _sendOffer();
      }
    } catch (e) {
      error = 'Call renegotiation failed: $e';
      notifyListeners();
    }
  }

  Future<void> handleRemoteAnswer(Map<String, dynamic> sdp) async {
    if (!ready || _pc == null) {
      _pendingAnswer = sdp;
      return;
    }
    // Guard against a stale answer for an offer we already rolled back
    // (should no longer happen with the polite/impolite split above, but a
    // thrown, uncaught setRemoteDescription here previously could leave
    // the connection unable to renegotiate again).
    if (_pc!.signalingState !=
        RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      return;
    }
    try {
      await _pc!.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
      );
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      // Answer to our take-over offer applied — make sure a video track the
      // peer started sending on a reused m-line actually gets bound/rendered.
      await _bindReceivingVideoTracks();
      _scheduleRendererRebind();
      SchedulerBinding.instance.addPostFrameCallback((_) {
        unawaited(_bindReceivingVideoTracks());
      });
    } catch (e) {
      error = 'Call renegotiation failed: $e';
      notifyListeners();
    }
  }

  Future<void> handleIce(Map<String, dynamic> candidate) async {
    // Wait until setRemoteDescription — early ICE was previously dropped.
    if (!ready || _pc == null || !_remoteDescriptionSet) {
      _pendingIce.add(candidate);
      return;
    }
    await _addIceCandidate(candidate);
  }

  Future<void> _addIceCandidate(Map<String, dynamic> candidate) async {
    try {
      await _pc?.addCandidate(
        RTCIceCandidate(
          candidate['candidate'] as String?,
          candidate['sdpMid'] as String?,
          (candidate['sdpMLineIndex'] as num?)?.toInt(),
        ),
      );
    } catch (_) {}
  }

  Future<void> toggleMic() async {
    if (!hasMicTrack) {
      await enableMic();
      return;
    }
    micOn = !micOn;
    for (final t in _local?.getAudioTracks() ?? []) {
      t.enabled = micOn;
    }
    // User gesture: retry remote HTML audio play (desktop autoplay).
    unawaited(ensureRemoteCallAudioPlaying(remoteRenderer: remoteRenderer));
    notifyListeners();
  }

  /// Open the microphone mid-session (control / screen sessions start without A/V).
  Future<void> enableMic() async {
    if (_disposed || _pc == null || hasMicTrack) return;
    MediaStream? mic;
    try {
      mic = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });
    } catch (e) {
      error = 'Microphone permission is required to talk. ($e)';
      notifyListeners();
      return;
    }
    if (_disposed) {
      await _releaseStream(mic);
      return;
    }
    final tracks = mic.getAudioTracks();
    if (tracks.isEmpty) {
      await _releaseStream(mic);
      error = 'No microphone track available.';
      notifyListeners();
      return;
    }
    final track = tracks.first;
    track.enabled = true;
    _local ??= await createLocalMediaStream('local');
    await _local!.addTrack(track);
    // Same Linux rule as retryCamera: never dispose the getUserMedia wrapper
    // while it still owns the track — that unregisters/stops capture.
    try {
      await mic.removeTrack(track);
    } catch (_) {}
    try {
      if (mic.getTracks().isEmpty) await mic.dispose();
    } catch (_) {}
    // Prefer upgrading an existing recv-only audio transceiver.
    final list = await _pc!.getTransceivers();
    RTCRtpTransceiver? audioT;
    for (final t in list) {
      if (t.stoped) continue;
      try {
        final kind = t.receiver.track?.kind ?? t.sender.track?.kind;
        if (kind == 'audio') {
          audioT = t;
          break;
        }
      } catch (_) {}
    }
    if (audioT != null) {
      try {
        await audioT.setDirection(TransceiverDirection.SendRecv);
      } catch (_) {}
      try {
        await audioT.sender.replaceTrack(track);
      } catch (_) {
        await _pc!.addTrack(track, _local!);
      }
    } else {
      await _pc!.addTrack(track, _local!);
    }
    micOn = true;
    error = null;
    notifyListeners();
    await _renegotiateAfterTrackChange();
  }

  Future<void> toggleCam() async {
    if (sharingScreen || isScreenCall) return;
    if (!hasCamTrack) {
      await retryCamera();
      return;
    }
    final cam = _local!.getVideoTracks().first;
    if (!_isCameraWiredToSender(cam)) {
      await retryCamera();
      return;
    }
    camOn = !camOn;
    for (final t in _local?.getVideoTracks() ?? []) {
      t.enabled = camOn;
    }
    notifyListeners();
  }

  /// Flip between the front and rear camera mid-call (Android/iOS).
  ///
  /// The capturer swaps its source in place, so the same video track/sender is
  /// kept — no renegotiation, and the peer sees the new angle immediately.
  /// Self-view mirroring follows the lens: front is mirrored, rear is not.
  Future<void> flipCamera() async {
    if (_disposed || _switchingCamera || !canFlipCamera) return;
    final local = _local;
    final tracks = local?.getVideoTracks() ?? const <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    final cam = tracks.firstWhere(_isCameraTrack, orElse: () => tracks.first);
    _switchingCamera = true;
    notifyListeners();
    try {
      // Do NOT treat the return value as a success flag: flutter_webrtc
      // returns the NEW facing (front = true, rear = false) on both Android
      // and iOS. A successful switch to the rear camera therefore returns
      // false — only a thrown platform error means the flip failed.
      await Helper.switchCamera(cam);
      camMirrored = !camMirrored;
      error = null;
    } catch (e) {
      error = 'Could not switch camera: $e';
    } finally {
      _switchingCamera = false;
      if (!_disposed) notifyListeners();
    }
  }

  bool _isCameraTrack(MediaStreamTrack track) {
    if (track.kind != 'video') return false;
    final label = (track.label ?? '').toLowerCase();
    return !label.contains('screen') && !label.contains('display');
  }

  bool _isCameraWiredToSender(MediaStreamTrack cam) {
    final senderTrack = _videoSender?.track;
    return senderTrack != null && senderTrack.id == cam.id;
  }

  MediaStreamTrack? _resolveCameraTrackForRestore(bool isScreenCall) {
    if (isScreenCall) return null;
    final saved = _savedCamTrack;
    if (saved != null) return saved;
    if (_local?.getVideoTracks().isNotEmpty == true) {
      return _local!.getVideoTracks().firstWhere(
        _isCameraTrack,
        orElse: () => _local!.getVideoTracks().first,
      );
    }
    return null;
  }

  Future<bool> _attachCameraTrackToSender(MediaStreamTrack? camTrack) async {
    if (_pc == null) return false;
    final transceiver = await _videoTransceiver();
    if (transceiver != null) {
      try {
        await transceiver.setDirection(TransceiverDirection.SendRecv);
      } catch (_) {}
      try {
        await transceiver.sender.replaceTrack(camTrack);
        _videoSender = transceiver.sender;
        return camTrack != null;
      } catch (_) {}
    }
    if (_videoSender != null) {
      try {
        await _videoSender!.replaceTrack(camTrack);
        return camTrack != null;
      } catch (_) {}
    }
    if (camTrack != null && _local != null) {
      try {
        _videoSender = await _pc!.addTrack(camTrack, _local!);
        _videoMid = null;
        return true;
      } catch (_) {}
    }
    final senders = await _pc!.getSenders();
    for (final s in senders) {
      if (s.track?.kind == 'video') {
        _videoSender = s;
        try {
          await s.replaceTrack(camTrack);
          return camTrack != null;
        } catch (_) {}
        break;
      }
    }
    return false;
  }

  /// Re-attempt to open the camera (e.g. once another app/browser tab
  /// releases it) and add it to the running call without restarting anything.
  Future<void> retryCamera() async {
    if (_disposed || sharingScreen || isScreenCall || _pc == null) return;
    MediaStreamTrack? track;
    MediaStream? cam;
    if (hasCamTrack) {
      track = _local!.getVideoTracks().firstWhere(
        _isCameraTrack,
        orElse: () => _local!.getVideoTracks().first,
      );
      if (_isCameraWiredToSender(track)) {
        if (!camOn) {
          camOn = true;
          track.enabled = true;
          notifyListeners();
        }
        return;
      }
      track.enabled = true;
    } else {
      try {
        cam = await navigator.mediaDevices.getUserMedia({
          'audio': false,
          'video': true,
        });
      } catch (_) {
        cam = await _tryAlternateCamera(audio: false);
      }
      if (_disposed) {
        await _releaseStream(cam);
        return;
      }
      if (cam == null || cam.getVideoTracks().isEmpty) {
        await _releaseStream(cam);
        error =
            'Camera still unavailable — it may be open in another app or browser tab.';
        notifyListeners();
        return;
      }
      track = cam.getVideoTracks().first;
      track.enabled = true;
      // A freshly opened mobile camera starts on the front lens.
      camMirrored = true;
      _local ??= await createLocalMediaStream('local');
      await _local!.addTrack(track);
      // Detach from the temporary getUserMedia stream WITHOUT disposing it first.
      // On Linux, MediaStream.dispose() erases the track from the native registry
      // and stops the capturer — then PeerConnection.addTrack fails with
      // "track is null" and replaceTrack sends a dead camera.
      try {
        await cam.removeTrack(track);
      } catch (_) {}
      try {
        if (cam.getTracks().isEmpty) await cam.dispose();
      } catch (_) {}
    }

    // Attach to the peer connection while the track is still registered.
    final transceiver = await _videoTransceiver();
    String? dirBefore;
    if (transceiver != null) {
      try {
        dirBefore = (await transceiver.getCurrentDirection())?.name;
      } catch (_) {}
      // RecvOnly/Inactive → prefer a fresh outbound m-line so the peer gets
      // onTrack (replaceTrack upgrades are unreliable on Linux→Firefox).
      final upgrading =
          dirBefore == 'RecvOnly' ||
          dirBefore == 'Inactive' ||
          dirBefore == null;
      if (upgrading) {
        try {
          _videoSender = await _pc!.addTrack(track, _local!);
          _videoMid = null;
        } catch (_) {
          try {
            await transceiver.setDirection(TransceiverDirection.SendRecv);
          } catch (_) {}
          try {
            await transceiver.sender.replaceTrack(track);
            _videoSender = transceiver.sender;
          } catch (_) {}
        }
      } else {
        try {
          await transceiver.setDirection(TransceiverDirection.SendRecv);
        } catch (_) {}
        try {
          await transceiver.sender.replaceTrack(track);
          _videoSender = transceiver.sender;
        } catch (_) {
          _videoSender = await _pc!.addTrack(track, _local!);
          _videoMid = null;
        }
      }
    } else {
      _videoSender = await _pc!.addTrack(track, _local!);
      _videoMid = null;
    }

    localRenderer.srcObject = null;
    localRenderer.srcObject = _local;
    unawaited(muteLocalRenderer(localRenderer));
    _scheduleRendererRebind();
    // We are now sending camera — stop treating later remote offers as
    // audio-only (which forced RecvOnly and killed outbound video).
    wantLocalVideo = true;
    camOn = true;
    error = null;
    notifyListeners();
    await _renegotiateAfterTrackChange();
  }

  Future<void> _renegotiateAfterTrackChange() async {
    await _sendOffer();
  }

  /// Every outgoing offer goes through here so [_makingOffer] always brackets
  /// the create/setLocalDescription pair — that's what lets [handleRemoteOffer]
  /// detect a same-moment offer coming from the peer (see [_makingOffer] doc).
  Future<void> _sendOffer() async {
    if (_pc == null) return;
    _makingOffer = true;
    try {
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      rt.sendOffer(callId: call.id, toUserId: peerId, sdp: offer.toMap());
    } finally {
      _makingOffer = false;
    }
  }

  Future<RTCRtpTransceiver?> _videoTransceiver() async {
    if (_pc == null) return null;
    final list = await _pc!.getTransceivers();

    // Stable path: the SDP mid never changes once negotiated. On web every
    // getTransceivers() call rewraps the sender/transceiver in a brand-new
    // Dart object, so identity checks always miss, and the id-based fallback
    // below is useless once the track has been replaced with null (exactly
    // the state right after a stop) — that combo silently broke "share again
    // after the other side stopped" because the mid-line could no longer be
    // relocated at all. Once we've found it once below, cache the mid so
    // every later stop/replace/take-over is a simple, reliable lookup.
    if (_videoMid != null) {
      for (final t in list) {
        if (t.stoped) continue;
        try {
          if (t.mid == _videoMid) return t;
        } catch (_) {}
      }
    }

    RTCRtpTransceiver? found;
    // Prefer the sender we already used for screen/camera.
    if (_videoSender != null) {
      for (final t in list) {
        if (t.stoped) continue;
        try {
          if (identical(t.sender, _videoSender)) {
            found = t;
            break;
          }
        } catch (_) {}
      }
      // Web wrappers may not be identical — match by current track id if any.
      if (found == null) {
        final id = _videoSender!.track?.id;
        if (id != null) {
          for (final t in list) {
            if (t.stoped) continue;
            if (t.sender.track?.id == id) {
              found = t;
              break;
            }
          }
        }
      }
    }
    if (found == null) {
      for (final t in list) {
        if (t.stoped) continue;
        if (t.sender.track?.kind == 'video' ||
            t.receiver.track?.kind == 'video') {
          found = t;
          break;
        }
      }
    }
    if (found == null) {
      for (final t in list) {
        if (t.stoped) continue;
        try {
          final codecs = t.sender.parameters.codecs;
          if (codecs?.any((c) => (c.kind ?? '') == 'video') == true) {
            found = t;
            break;
          }
        } catch (_) {}
      }
    }
    if (found != null) {
      try {
        _videoMid = found.mid;
      } catch (_) {}
    }
    return found;
  }

  Future<void> toggleScreenShare() async {
    if (sharingScreen) {
      await _stopScreenShare();
      return;
    }
    if (peerSharingScreen && !remoteShareStopped) {
      error = 'Wait for the other person to stop sharing first';
      notifyListeners();
      return;
    }
    // Prefer [startScreenShare] from UI (Privet picker keeps Firefox activation).
    try {
      final display = await captureDisplayMedia();
      await startScreenShare(display);
    } catch (e) {
      error = 'Screen share failed: $e';
      notifyListeners();
    }
  }

  /// Attach a display stream captured under a user gesture (share picker).
  Future<void> startScreenShare(MediaStream display, {String? sourceId}) async {
    MediaStreamTrack? previousVideoTrack;
    var shareAnnounced = false;
    try {
      if (sharingScreen) {
        await _stopScreenShare();
      }
      if (peerSharingScreen && !remoteShareStopped) {
        error = 'Wait for the other person to stop sharing first';
        for (final t in display.getTracks()) {
          await t.stop();
        }
        await display.dispose();
        notifyListeners();
        return;
      }
      // Taking over after peer stop — clear the lock locally immediately.
      peerSharingScreen = false;
      remoteShareStopped = false;

      await stripDisplayAudioTracks(display);
      final tracks = display.getVideoTracks();
      if (tracks.isEmpty) {
        throw StateError('No screen video track.');
      }
      final screenTrack = tracks.first;

      // Reuse the existing video m-line when possible (recv-only after peer
      // stopped). Always renegotiate so the peer starts receiving our share.
      final transceiver = await _videoTransceiver();
      if (transceiver != null) {
        previousVideoTrack = transceiver.sender.track;
        if (previousVideoTrack != null && _isCameraTrack(previousVideoTrack)) {
          _savedCamTrack = previousVideoTrack;
        }
        try {
          await transceiver.setDirection(TransceiverDirection.SendRecv);
        } catch (_) {
          try {
            await transceiver.setDirection(TransceiverDirection.SendOnly);
          } catch (_) {}
        }
        try {
          await transceiver.sender.replaceTrack(screenTrack);
          _videoSender = transceiver.sender;
        } catch (_) {
          _videoSender = await _pc!.addTrack(screenTrack, display);
          _videoMid = null; // New transceiver — forget the old mid.
        }
      } else if (_videoSender != null) {
        previousVideoTrack = _videoSender!.track;
        if (previousVideoTrack != null && _isCameraTrack(previousVideoTrack)) {
          _savedCamTrack = previousVideoTrack;
        }
        try {
          await _videoSender!.replaceTrack(screenTrack);
        } catch (_) {
          _videoSender = await _pc!.addTrack(screenTrack, display);
          _videoMid = null;
        }
      } else {
        _videoSender = await _pc!.addTrack(screenTrack, display);
        _videoMid = null;
      }
      if (_savedCamTrack == null &&
          _local?.getVideoTracks().isNotEmpty == true) {
        for (final t in _local!.getVideoTracks()) {
          if (_isCameraTrack(t)) {
            _savedCamTrack = t;
            break;
          }
        }
      }
      _display = display;
      _displaySourceId = sourceId ?? lastDesktopCaptureSourceId;
      sharingScreen = true;
      everSharedLocally = true;
      // Status-only while sharing — do not paint our own capture locally.
      // Keep remoteShareStopped so peer's leftover receiver track cannot
      // resurrect as a frozen frame when we later stop presenting.
      _purgeStaleRemoteVideo(markStopped: true);
      try {
        localRenderer.srcObject = null;
      } catch (_) {}
      await _clearLocalPreview();
      _scheduleRendererRebind();
      screenTrack.onEnded = () {
        if (_disposed) return;
        _stopScreenShare();
      };
      // Signal first so the peer unlocks / shows "peer sharing", then SDP.
      await _announceShareStarted();
      shareAnnounced = true;
      // Best-effort geometry for control mapping (host).
      final settings = screenTrack.getSettings();
      final gw = (settings['width'] as num?)?.toInt();
      final gh = (settings['height'] as num?)?.toInt();
      if (gw != null && gh != null) {
        await remoteControl?.updateLocalGeometry(gw, gh);
      }
      await applyRemoteControlQuality(
        remoteControl?.quality ?? RemoteControlQuality.balanced,
      );
      await remoteControl?.publishDisplaysNow(activeId: _displaySourceId);
      await _renegotiateAfterTrackChange();
      _scheduleRendererRebind();
      notifyListeners();
    } catch (e) {
      error = 'Screen share failed: $e';
      if (shareAnnounced) {
        rt.sendShareStopped(callId: call.id, toUserId: peerId);
      }
      try {
        final transceiver = await _videoTransceiver();
        if (transceiver != null) {
          await transceiver.sender.replaceTrack(previousVideoTrack);
          _videoSender = transceiver.sender;
        } else {
          await _videoSender?.replaceTrack(previousVideoTrack);
        }
      } catch (_) {}
      _display = null;
      sharingScreen = false;
      if (call.mode == 'screen' || call.mode == 'control') {
        remoteShareStopped = true;
      }
      localRenderer.srcObject = _local;
      _scheduleRendererRebind();
      for (final t in display.getTracks()) {
        await t.stop();
      }
      try {
        await display.dispose();
      } catch (_) {}
      await stopDisplayCaptureService();
      notifyListeners();
    }
  }

  void _onRemoteVideoEnded(MediaStreamTrack track) {
    if (_disposed) return;
    // Drop the renderer stream so the UI cannot keep painting a frozen frame.
    final current = remoteRenderer.srcObject;
    if (current != null) {
      final stillLiveVideo = current.getVideoTracks().any(
        (t) => t.id != track.id && t.enabled && t.muted != true,
      );
      if (!stillLiveVideo) {
        // Flags first → placeholder stage, then detach (avoids black Texture).
        remoteHasVideo = false;
        if (call.mode == 'screen' ||
            call.mode == 'control' ||
            peerSharingScreen) {
          remoteShareStopped = true;
          peerSharingScreen = false;
          _clearPeerShareControlMeta();
          unawaited(remoteControl?.onRemoteShareStopped());
        }
        notifyListeners();
        try {
          remoteRenderer.srcObject = null;
        } catch (_) {}
      }
    } else {
      remoteHasVideo = false;
      if (call.mode == 'screen' ||
          call.mode == 'control' ||
          peerSharingScreen) {
        remoteShareStopped = true;
        peerSharingScreen = false;
        _clearPeerShareControlMeta();
        unawaited(remoteControl?.onRemoteShareStopped());
      }
      notifyListeners();
    }
  }

  void clearRemoteShare() {
    _purgeStaleRemoteVideo(markStopped: true);
    unawaited(remoteControl?.onRemoteShareStopped());
  }

  /// Drop remote video UI + disarm unmute/ended handlers so a stopped peer
  /// share cannot resurrect as a frozen last frame after we present/stop.
  void _purgeStaleRemoteVideo({required bool markStopped}) {
    _remoteVideoMuteTimer?.cancel();
    remoteHasVideo = false;
    if (markStopped) {
      remoteShareStopped = true;
      peerSharingScreen = false;
      _clearPeerShareControlMeta();
    }
    notifyListeners();
    try {
      final stream = remoteRenderer.srcObject;
      if (stream != null) {
        for (final t in stream.getTracks()) {
          _clearTrackCallbacks(t);
        }
      }
    } catch (_) {}
    try {
      remoteRenderer.srcObject = null;
    } catch (_) {}
  }

  /// True when we must not paint incoming video (we are presenting, or the
  /// peer explicitly stopped and has not started again).
  bool get _blockStaleRemoteVideo =>
      sharingScreen || (remoteShareStopped && !peerSharingScreen);

  void _clearPeerShareControlMeta() {
    peerShareControllable = false;
    peerShareControlPlatform = '';
    peerShareControlBackend = '';
    peerShareControlDetail = '';
  }

  Future<void> _announceShareStarted() async {
    final cap = await remoteControl?.refreshCapability();
    rt.sendShareStarted(
      callId: call.id,
      toUserId: peerId,
      controllable: cap?.canInject == true,
      controlPlatform: cap?.platform ?? '',
      controlBackend: cap?.backend ?? '',
      controlDetail: cap?.detail ?? '',
    );
  }

  Future<void> _clearLocalPreview() async {
    final old = _localPreview;
    _localPreview = null;
    if (old == null) return;
    try {
      if (identical(localRenderer.srcObject, old)) {
        localRenderer.srcObject = null;
      }
    } catch (_) {}
    // Don't stop tracks — they belong to [_display] / the sender.
    try {
      await old.dispose();
    } catch (_) {}
  }

  Future<void> _stopScreenShare() async {
    if (_disposed || !sharingScreen) return;
    // Explicit signal — browsers often leave a frozen last frame when the
    // track is merely stopped/replaced, without firing mute/ended to the peer.
    rt.sendShareStopped(callId: call.id, toUserId: peerId);
    await remoteControl?.onLocalShareStopped();

    final isScreenCall = call.mode == 'screen' || call.mode == 'control';
    final camTrack = _resolveCameraTrackForRestore(isScreenCall);

    // Drop share UI first — never leave a capture Texture mounted (black /
    // last-frame).
    sharingScreen = false;
    if (isScreenCall) {
      remoteShareStopped = true;
      _purgeStaleRemoteVideo(markStopped: true);
    } else {
      // Mid-call share on video/audio: do not set remoteShareStopped — that
      // blocks the peer's camera from rebinding via [_blockStaleRemoteVideo].
      _purgeStaleRemoteVideo(markStopped: false);
      remoteShareStopped = false;
    }
    try {
      localRenderer.srcObject = null;
    } catch (_) {}
    await _clearLocalPreview();
    notifyListeners();

    // Stop sending screen frames.
    for (final t in _display?.getVideoTracks() ?? []) {
      t.enabled = false;
    }

    final restored = await _attachCameraTrackToSender(camTrack);
    if (camTrack != null) {
      camTrack.enabled = camOn;
      wantLocalVideo = true;
    }
    _savedCamTrack = null;

    for (final t in _display?.getTracks() ?? []) {
      await t.stop();
    }
    // Avoid MediaStream.dispose() on Linux while the PC may still hold refs —
    // stop tracks is enough; drop the Dart handle.
    _display = null;
    _displaySourceId = null;
    try {
      await stopDisplayCaptureService();
    } catch (_) {}
    // Restore camera preview only when this wasn't a screen-only call.
    if (camTrack != null && _local != null) {
      localRenderer.srcObject = _local;
    }
    _scheduleRendererRebind();
    notifyListeners();

    // Renegotiate after a short delay so the peer sees camera again. Skip on
    // dedicated screen calls (no camera to restore).
    if (restored && camTrack != null && !isScreenCall) {
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 350), () async {
          if (_disposed || sharingScreen) return;
          await _renegotiateAfterTrackChange();
        }),
      );
    }
  }

  /// Re-attach streams after RTCVideoView remounts (minimize/maximize on web).
  /// flutter_webrtc reuses a fixed video element id per renderer — remounts can
  /// leave a stale DOM node and a frozen frame until srcObject is rebound.
  ///
  /// Native Linux: null↔set thrash re-registers Flutter pixel-buffer textures
  /// and has crashed mid-call (share handoff, PiP, minimize). Skip the detach;
  /// [notifyListeners] is enough for RTCVideoView to pick up existing frames.
  void rebindRenderers() {
    if (_disposed) return;
    if (!kIsWeb) {
      notifyListeners();
      return;
    }
    final local = localRenderer.srcObject;
    final remote = remoteRenderer.srcObject;
    localRenderer.srcObject = null;
    remoteRenderer.srcObject = null;
    if (local != null) {
      localRenderer.srcObject = local;
      unawaited(muteLocalRenderer(localRenderer));
    }
    if (remote != null) {
      remoteRenderer.srcObject = remote;
      unawaited(ensureRemoteCallAudioPlaying(remoteRenderer: remoteRenderer));
    }
    notifyListeners();
  }

  void _scheduleRendererRebind() {
    if (_disposed) return;
    // Native texture null↔set is expensive on Linux/NVIDIA; web needs it for
    // DOM remounts after minimize/maximize.
    if (!kIsWeb) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      rebindRenderers();
      wakeUiAfterMediaDialog();
    });
  }

  Future<void> requestRemoteControl() async {
    final blocked = remoteControlBlockedReason;
    if (blocked != null) {
      await remoteControl?.rejectRequest(blocked);
      notifyListeners();
      return;
    }
    await remoteControl?.requestControl();
    notifyListeners();
  }

  Future<void> grantRemoteControl() async {
    await remoteControl?.grantControl();
    // Hosting: drop the nested local screen preview (capture still sends).
    if (remoteControl?.state.isHost == true) {
      try {
        localRenderer.srcObject = null;
      } catch (_) {}
      _scheduleRendererRebind();
    }
    notifyListeners();
  }

  void denyRemoteControl({String reason = 'Remote control was denied.'}) {
    remoteControl?.denyControl(reason: reason);
    notifyListeners();
  }

  Future<void> revokeRemoteControl() async {
    await remoteControl?.revokeControl();
    notifyListeners();
  }

  Future<void> setRemoteControlQuality(RemoteControlQuality mode) async {
    await remoteControl?.setQuality(mode);
    notifyListeners();
  }

  Future<void> switchRemoteControlDisplay(String sourceId) async {
    if (!sharingScreen || sourceId.isEmpty) return;
    if (_displaySourceId == sourceId) return;
    try {
      final next = await captureDisplayMedia(
        prefer: DisplayShareSurface.monitor,
        sourceId: sourceId,
      );
      await stripDisplayAudioTracks(next);
      final tracks = next.getVideoTracks();
      if (tracks.isEmpty) {
        for (final t in next.getTracks()) {
          await t.stop();
        }
        await next.dispose();
        return;
      }
      final screenTrack = tracks.first;
      final old = _display;
      final transceiver = await _videoTransceiver();
      if (transceiver != null) {
        await transceiver.sender.replaceTrack(screenTrack);
        _videoSender = transceiver.sender;
      } else if (_videoSender != null) {
        await _videoSender!.replaceTrack(screenTrack);
      } else {
        _videoSender = await _pc!.addTrack(screenTrack, next);
      }
      _display = next;
      _displaySourceId = sourceId;
      // Still no local mirror of the capture — status chrome covers sharing.
      try {
        localRenderer.srcObject = null;
      } catch (_) {}
      await _clearLocalPreview();
      screenTrack.onEnded = () {
        if (_disposed) return;
        _stopScreenShare();
      };
      final settings = screenTrack.getSettings();
      final gw = (settings['width'] as num?)?.toInt();
      final gh = (settings['height'] as num?)?.toInt();
      if (gw != null && gh != null) {
        await remoteControl?.updateLocalGeometry(gw, gh);
      }
      await applyRemoteControlQuality(
        remoteControl?.quality ?? RemoteControlQuality.balanced,
      );
      await remoteControl?.publishDisplaysNow(activeId: sourceId);
      if (old != null) {
        for (final t in old.getTracks()) {
          try {
            await t.stop();
          } catch (_) {}
        }
        try {
          await old.dispose();
        } catch (_) {}
      }
      _scheduleRendererRebind();
      notifyListeners();
    } catch (e) {
      error = 'Could not switch display: $e';
      notifyListeners();
    }
  }

  Future<List<RemoteDisplayInfo>> _listRemoteControlDisplays() async {
    final sources = await listDesktopScreens();
    return [
      for (final s in sources)
        RemoteDisplayInfo(
          id: s.id,
          name: s.name.isNotEmpty ? s.name : 'Display',
        ),
    ];
  }

  Future<void> applyRemoteControlQuality(RemoteControlQuality mode) async {
    final track = _display?.getVideoTracks().isNotEmpty == true
        ? _display!.getVideoTracks().first
        : _videoSender?.track;
    if (track == null || track.kind != 'video') return;

    final int maxW;
    final int maxH;
    final double maxFps;
    final int maxBitrate;
    final double scaleDown;
    switch (mode) {
      case RemoteControlQuality.quality:
        maxW = 2560;
        maxH = 1440;
        maxFps = 60;
        maxBitrate = 10 * 1000 * 1000;
        scaleDown = 1.0;
      case RemoteControlQuality.balanced:
        maxW = 1600;
        maxH = 900;
        maxFps = 30;
        maxBitrate = 3 * 1000 * 1000;
        scaleDown = 1.25;
      case RemoteControlQuality.speed:
        maxW = 960;
        maxH = 540;
        maxFps = 20;
        maxBitrate = 900 * 1000;
        scaleDown = 2.0;
    }

    try {
      await track.applyConstraints({
        'width': {'ideal': maxW, 'max': maxW},
        'height': {'ideal': maxH, 'max': maxH},
        'frameRate': {'ideal': maxFps, 'max': maxFps},
      });
    } catch (_) {}

    final sender = _videoSender;
    if (sender == null) return;
    try {
      final params = sender.parameters;
      var encodings = params.encodings;
      if (encodings == null || encodings.isEmpty) {
        encodings = [RTCRtpEncoding()];
        params.encodings = encodings;
      }
      for (final e in encodings) {
        e.active = true;
        e.maxBitrate = maxBitrate;
        e.maxFramerate = maxFps.round();
        // Desktop capturers often ignore applyConstraints — scaling the
        // encoded stream is what actually changes Balanced / Speed.
        e.scaleResolutionDownBy = scaleDown;
      }
      // Prefer sharpness in Quality; allow fps tradeoff in Speed.
      params.degradationPreference = mode == RemoteControlQuality.quality
          ? RTCDegradationPreference.MAINTAIN_RESOLUTION
          : mode == RemoteControlQuality.speed
          ? RTCDegradationPreference.MAINTAIN_FRAMERATE
          : RTCDegradationPreference.BALANCED;
      await sender.setParameters(params);
    } catch (e) {
      debugPrint('applyRemoteControlQuality setParameters failed: $e');
    }
  }

  Future<void> disposeSession() async {
    if (_disposed) return;
    _disposed = true;
    // #region agent log
    agentDebugLog(
      hypothesisId: 'H4',
      location: 'state.dart:disposeSession',
      message: 'disposeSession begin',
      data: {'callId': call.id, 'mode': call.mode, 'native': !kIsWeb},
    );
    final disposeSw = Stopwatch()..start();
    void step(String name) {
      agentDebugLog(
        hypothesisId: 'H4',
        location: 'state.dart:disposeSession',
        message: 'dispose step',
        data: {
          'callId': call.id,
          'step': name,
          'elapsedMs': disposeSw.elapsedMilliseconds,
        },
      );
    }

    // #endregion
    ready = false;
    _remoteVideoMuteTimer?.cancel();
    _remoteVideoMuteTimer = null;
    micOn = false;
    camOn = false;
    sharingScreen = false;
    remoteHasVideo = false;

    final pc = _pc;
    _pc = null;
    _videoSender = null;
    _videoMid = null;
    final ownedDisplay = _display;
    _display = null;
    _displaySourceId = null;
    final ownedLocal = _local;
    _local = null;
    final ownedPreview = _localPreview;
    _localPreview = null;

    // 1) Kill async callbacks so nothing re-enters during teardown.
    if (pc != null) {
      try {
        pc.onTrack = null;
      } catch (_) {}
      try {
        pc.onIceCandidate = null;
      } catch (_) {}
      try {
        pc.onDataChannel = null;
      } catch (_) {}
    }
    for (final t in ownedDisplay?.getTracks() ?? const <MediaStreamTrack>[]) {
      _clearTrackCallbacks(t);
    }
    for (final t in ownedLocal?.getTracks() ?? const <MediaStreamTrack>[]) {
      _clearTrackCallbacks(t);
    }
    step('callbacks');

    try {
      await remoteControl?.dispose();
    } catch (_) {}
    remoteControl = null;
    step('remoteControl');

    // 2) Detach GPU textures from tracks, then dispose renderers BEFORE
    // closing the PC. Reverse order left OnFrame → MarkTextureFrameAvailable
    // hitting a half-dead registrar ("corrupted size vs. prev_size").
    try {
      localRenderer.srcObject = null;
    } catch (_) {}
    try {
      remoteRenderer.srcObject = null;
    } catch (_) {}
    step('srcObject-null');

    try {
      await localRenderer.dispose();
    } catch (_) {}
    try {
      await remoteRenderer.dispose();
    } catch (_) {}
    step('renderers');

    // 3) Close PeerConnection (releases sender/receiver track refs).
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
      // Skip pc.dispose() on native — close() is enough and dispose() raced
      // capturer cleanup into heap corruption on End call.
      if (kIsWeb) {
        try {
          await pc.dispose();
        } catch (_) {}
      }
    }
    step('pc');

    // 4) Stop owned tracks. Do NOT MediaStream.dispose() on native — that
    // erases the capturer registry and double-frees with PC teardown.
    Future<void> stopTracks(MediaStream? stream) async {
      if (stream == null) return;
      for (final t in stream.getTracks()) {
        try {
          await t.stop();
        } catch (_) {}
      }
      if (kIsWeb) {
        try {
          await stream.dispose();
        } catch (_) {}
      }
    }

    await stopTracks(ownedPreview);
    await stopTracks(ownedDisplay);
    try {
      await stopDisplayCaptureService();
    } catch (_) {}
    await stopTracks(ownedLocal);
    await stopTracks(preparedLocal);
    await stopTracks(preparedDisplay);
    step('tracks');

    // #region agent log
    agentDebugSetHasCall(false);
    agentDebugLog(
      hypothesisId: 'H4',
      location: 'state.dart:disposeSession',
      message: 'disposeSession end',
      data: {'callId': call.id, 'elapsedMs': disposeSw.elapsedMilliseconds},
    );
    // #endregion
  }

  static void _clearTrackCallbacks(MediaStreamTrack? track) {
    if (track == null) return;
    try {
      track.onMute = null;
    } catch (_) {}
    try {
      track.onUnMute = null;
    } catch (_) {}
    try {
      track.onEnded = null;
    } catch (_) {}
  }

  Future<void> _releaseDisplayCapture({required bool announce}) async {
    if (_display == null && !sharingScreen) return;
    // Clear before stop() so track.onEnded cannot re-enter [_stopScreenShare].
    final wasSharing = sharingScreen;
    sharingScreen = false;
    if (announce && wasSharing) {
      try {
        rt.sendShareStopped(callId: call.id, toUserId: peerId);
      } catch (_) {}
      try {
        await remoteControl?.onLocalShareStopped();
      } catch (_) {}
    }
    final display = _display;
    _display = null;
    if (display != null) {
      for (final t in display.getTracks()) {
        try {
          t.onEnded = null;
        } catch (_) {}
        try {
          t.enabled = false;
        } catch (_) {}
        try {
          await t.stop();
        } catch (_) {}
      }
      // Native: skip MediaStream.dispose — registry erase races PC teardown.
      if (kIsWeb) {
        try {
          await display.dispose();
        } catch (_) {}
      }
    }
    try {
      await stopDisplayCaptureService();
    } catch (_) {}
  }

  Future<void> _releasePeerConnection() async {
    final pc = _pc;
    _pc = null;
    _videoSender = null;
    _videoMid = null;
    if (pc == null) return;
    try {
      await pc.close();
    } catch (_) {}
    try {
      await pc.dispose();
    } catch (_) {}
  }

  Future<void> _releaseRenderers() async {
    try {
      localRenderer.srcObject = null;
    } catch (_) {}
    try {
      remoteRenderer.srcObject = null;
    } catch (_) {}
    try {
      await localRenderer.dispose();
    } catch (_) {}
    try {
      await remoteRenderer.dispose();
    } catch (_) {}
  }

  static Future<void> _stopTrack(MediaStreamTrack track) async {
    try {
      await track.stop();
    } catch (_) {}
  }

  static Future<void> _releaseStream(MediaStream? stream) async {
    if (stream == null) return;
    for (final t in stream.getTracks()) {
      await _stopTrack(t);
    }
    try {
      await stream.dispose();
    } catch (_) {}
  }
}

class PrivetState extends ChangeNotifier {
  PrivetState() {
    _api = ApiClient();
    _rt = RealtimeClient(url: _api.wsUrl);
    _rt.addHandler(_onEvent);
    _rt.onReconnected = () {
      unawaited(_resyncAfterReconnect(forceActiveHistory: _isMobilePlatform));
    };
    _disposeVisibility = onDocumentVisible(_onTabVisible);
    // Install focus hooks early (web document focus / desktop window focus).
    documentHasFocus;
  }

  late final ApiClient _api;
  late final RealtimeClient _rt;
  String? _fcmToken;
  bool _mobilePushAttached = false;
  bool _androidCallChannelAttached = false;
  final _uuid = const Uuid();
  void Function()? _disposeVisibility;
  Timer? _focusedReadTimer;
  Timer? _inboxReconcileTimer;

  /// Last time the window regained focus and we re-checked the socket / inbox.
  DateTime? _lastVisibleResyncAt;
  DateTime? _pausedAt;
  bool _resyncingAfterReconnect = false;
  bool _resyncAgainAfterReconnect = false;

  /// Hard cap on a single sync request. A dead mobile network leaves `http`
  /// futures pending for minutes; without this a stuck fetch keeps
  /// [_historyLoading] / [_resyncingAfterReconnect] latched and every later
  /// resume becomes a no-op until the app is restarted.
  static const Duration _syncTimeout = Duration(seconds: 15);
  final Set<String> _historyResyncQueued = {};
  SharedPreferences? _prefsCache;

  /// Keep under the peer clear window and above the server rate limit so
  /// refreshes are not dropped (matched 2s/2s used to lag ~3–4s).
  final _typingThrottle = Throttle(const Duration(milliseconds: 800));
  String? _typingThrottleChatId;

  /// conversationId:userId → when we last applied a message from that peer.
  /// Used to drop late typing pulses that race after their send.
  final Map<String, DateTime> _lastPeerMessageAt = {};
  String? _lastDraftText;

  /// Scoped UI ticks — listeners rebuild only the regions that care.
  /// [sessionTick]: boot / auth / theme / accent / low-resource.
  /// [shellTick]: active conversation identity (pane structure).
  /// [inboxTick]: conversation list / directory / unread.
  /// [chatTick]: messages / reactions / uploads in the open chat.
  /// [typingTick]: peer typing indicator only.
  /// [callTick]: ringing / active call / mini-call chrome.
  /// [reopenChatTick]: tapping the already-active chat in the sidebar — the open
  /// ConversationPane closes its pane overlays (tasks / shared media) and shows the chat.
  final ValueNotifier<int> sessionTick = ValueNotifier(0);
  final ValueNotifier<int> shellTick = ValueNotifier(0);
  final ValueNotifier<int> inboxTick = ValueNotifier(0);
  final ValueNotifier<int> chatTick = ValueNotifier(0);
  final ValueNotifier<int> typingTick = ValueNotifier(0);
  final ValueNotifier<int> callTick = ValueNotifier(0);
  final ValueNotifier<int> reopenChatTick = ValueNotifier(0);

  /// Epoch until first real pointer/keyboard activity (see [noteUserPresence]).
  DateTime _lastUserPresence = DateTime.fromMillisecondsSinceEpoch(0);

  PrivetUser? user;
  List<Conversation> conversations = [];
  List<PrivetUser> directory = [];
  final Map<String, List<ChatMessage>> messagesByChat = {};

  /// Chats whose initial history page has finished loading from the API.
  final Set<String> historyLoaded = {};
  final Set<String> _historyLoading = {};
  final Map<String, bool> hasMoreByChat = {};
  final Set<String> loadingOlder = {};

  /// Realtime messages that arrived before history finished loading.
  final Map<String, List<ChatMessage>> _pendingWsMessages = {};
  static const int messagePageSize = 40;

  /// Read cursor when a chat was opened — used for # summarize unread after mark-read.
  final Map<String, String?> _aiUnreadSince = {};
  final Map<String, List<TaskItem>> tasksByChat = {};
  final Map<String, List<TaskItem>> taskHistoryByChat = {};
  final Map<String, bool> taskHistoryHasMoreByChat = {};
  final Set<String> taskHistoryLoadingOlder = {};
  static const int taskHistoryPageSize = 20;
  final Map<String, List<PaymentReminder>> remindersByChat = {};
  final Map<String, List<PaymentReminder>> reminderHistoryByChat = {};
  final Set<String> online = {};
  final Map<String, DateTime> lastSeen = {};
  List<PrivetUser> blocked = [];
  String? activeConversationId;

  /// Composer emoji panel is open. Android back must close it (like the soft
  /// keyboard) before [clearActiveConversation] — nested [PopScope]s both fire.
  bool emojiPanelOpen = false;

  void setEmojiPanelOpen(bool open) {
    if (emojiPanelOpen == open) return;
    emojiPanelOpen = open;
  }

  /// Active-chat typer (convenience mirror of [typingByChat]).
  String? typingUserId;

  /// conversationId → userId currently typing (for inbox + chat chrome).
  final Map<String, String> typingByChat = {};
  final Map<String, Timer> _typingClearTimers = {};
  String? error;
  bool booting = true;
  bool busy = false;
  bool uploading = false;

  /// Contacts allowed to control this host without an Allow dialog while the
  /// app stays open (cleared on logout).
  final Set<String> autoAllowControlUserIds = {};

  /// Conversation id whose [ConversationPane] is currently mounted, if any.
  String? _surfaceChatId;

  bool get chatSurfaceMounted =>
      _surfaceChatId != null && _surfaceChatId == activeConversationId;

  Map<String, String>? welcomeCredentials;

  /// Handle from `?invite=` — join via invitation link.
  String? pendingInviteHandle;

  /// Preview of the inviter (from GET /auth/invite/:handle).
  Map<String, dynamic>? invitePreview;

  /// Conversation opened after accepting an invite (DM with inviter).
  String? _pendingOpenConversationId;

  /// Payload received from another Android app's share sheet, waiting to be
  /// routed to a conversation through the "Send to…" picker. Cleared when the
  /// user picks a chat (or dismisses the picker).
  SharedDraft? pendingShare;

  /// Saved AI profiles (key + model). Device-local.
  List<AiProfile> aiProfiles = [];

  /// Which profile is selected for # commands.
  String? activeAiProfileId;

  /// Opt-in master switch.
  bool aiEnabled = false;

  /// Play a sound on incoming messages (device-local, default on).
  bool soundEnabled = true;

  /// Which incoming-message ding to play (device-local).
  String messageSoundId = defaultMessageSoundId;

  /// Show OS/browser notification toasts on incoming messages (device-local).
  bool notificationsEnabled = true;

  /// Suggest emoticon shortcodes and AI commands while typing (device-local).
  bool autocompleteEnabled = true;

  /// Show the greeting bar above the composer (device-local). Off stays off
  /// until the user turns it back on — no day-roll or idle auto-show.
  bool greetingButtonEnabled = true;

  /// English personal trainer: grammar check before each English send.
  bool englishTrainerEnabled = false;

  /// Device-local trainer progress (streaks, XP, mistakes, last grade).
  TrainerStats trainerStats = TrainerStats();

  /// Recent greeting drafts by style(+philosopher) so regenerate stays fresh.
  final Map<String, List<String>> _recentGreetingDrafts = {};
  static const int _maxRecentGreetingDrafts = 6;

  /// Local-only greeting names keyed by peer user id (device-local).
  /// Used by Say hi so drafts address “Hi, Geoffrey,” instead of their handle.
  final Map<String, String> _contactGreetingNames = {};

  /// Auto-fix common typos, red-underline misspelled words, and use the native
  /// keyboard autocorrect/suggestion strip on mobile (device-local).
  bool autocorrectEnabled = true;

  /// Block (Ubuntu terminal / vim) composer caret. Off = thin beam. Same blink
  /// speed and accent color cycle either way (device-local, default on).
  bool terminalCursorEnabled = true;

  /// User-defined shortcode slots (`:)` → emoji). Overrides builtins.
  List<CustomShortcode> customShortcodes = defaultCustomShortcodes();

  /// True when the OS-level notification permission is OFF for this app (the
  /// user dismissed the one-time system dialog). Incoming calls cannot ring
  /// through a full-screen notification in that state, so the shell surfaces
  /// a "open settings to enable" prompt once.
  bool notificationsDenied = false;

  /// Prefer lower RAM/CPU: static emoji, no UI motion, capped image decode.
  /// Manual Profile toggle, or one-shot GPU probe when preference is unset.
  /// Capable GPUs (e.g. RTX) stay animated; software GL gets cheap mode.
  bool lowResourceMode = false;

  /// High-refresh smooth-motion tier. Auto-detected from GPU + display rate
  /// (capable GPU on >= 70 Hz), overridable from the Profile toggle. Weak
  /// GPUs / 60 Hz screens keep the standard paths.
  bool smoothMotionMode = false;

  /// Legacy toast flag (auto-detect removed; kept so old builds don't break).
  bool lowResourceAutoHint = false;

  /// App appearance mode (device-local). Applied by the root [MaterialApp].
  ThemeMode themeMode = ThemeMode.dark;

  /// Inbox weather chip units (device-local).
  WeatherUnit weatherUnit = WeatherUnit.celsius;
  WeatherWindUnit weatherWindUnit = WeatherWindUnit.kmh;
  WeatherPressureUnit weatherPressureUnit = WeatherPressureUnit.hpa;
  WeatherPrecipUnit weatherPrecipUnit = WeatherPrecipUnit.mm;

  /// Manual or last-known IP weather place (device-local). Null → resolve via IP.
  WeatherPlace? weatherPlace;

  /// On-device home news interests (clicks / like / hide). Not synced.
  HomeNewsPrefs homeNewsPrefs = HomeNewsPrefs();

  /// Chosen accent seed (device-local). Derived per light/dark in PrivetTheme.
  Color accent = const Color(0xFFB6F24A);

  /// Accent option id (device-local). Distinguishes Yellow vs Tape (same hue).
  String accentId = 'lime';

  /// How new bubbles enter the open chat (device-local).
  MessageEntranceStyle messageEntranceStyle = MessageEntranceStyle.defaultStyle;

  /// Chat background id (device-local). `none`, `doodle:*`, `soft:*`, `custom`.
  String chatWallpaperId = ChatWallpaperCatalog.noneId;

  /// Uploaded wallpaper bytes, when [chatWallpaperId] is `custom`.
  Uint8List? chatWallpaperCustomBytes;

  /// Chat message body text size in logical px (device-local, default 15).
  /// Message bubbles render body text at this size; Ctrl+scroll over the chat
  /// zooms it in/out and the Profile sheet has a manual slider.
  double chatFontSize = 15.0;

  /// Task text size in logical px (device-local, default 14), independent of
  /// [chatFontSize]. Ctrl+scroll over the Tasks pane adjusts it; prefs persist it.
  double taskFontSize = 14.0;

  /// Task rows the user has expanded (subtasks/attachments visible).
  /// Device-local; persisted across restarts so expand/collapse positions
  /// survive closing the app. Default is collapsed.
  final Set<String> _expandedTaskIds = {};

  bool isTaskExpanded(String taskId) => _expandedTaskIds.contains(taskId);

  /// Persists a task row's expand/collapse state (remembered across restarts).
  /// Notifies so the Tasks pane updates immediately (same tick as chat zoom).
  Future<void> setTaskExpanded(String taskId, bool expanded) async {
    final changed = expanded
        ? _expandedTaskIds.add(taskId)
        : _expandedTaskIds.remove(taskId);
    if (!changed) return;
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setString(
      'privet_task_expanded',
      jsonEncode(_expandedTaskIds.toList()..sort()),
    );
  }

  /// Default font family for message body text (device-local, '' = Default).
  /// A [kMessageFonts] key picked in the "Aa" picker; every chat renders
  /// message text in it unless the message carries an explicit `[font=…]` run.
  String chatFontFamily = '';

  /// Font family from before an accent forced Courier/Garamond (hacker/tape).
  /// Restored when the user leaves that accent. '' means Default.
  String? _chatFontBeforeAccent;

  /// Where # AI commands are allowed once enabled (legacy prefs; sharing is # vs #me).
  AiUsageScope aiScope = AiUsageScope.onlyMe;

  /// From GET /ai/status — server env defaults (never includes secret values).
  bool serverAiConfigured = false;
  bool serverGeminiConfigured = false;
  String? serverAiProvider;
  String? serverDeepseekModel;
  String? serverGeminiModel;

  AiProfile? get activeAiProfile {
    if (aiProfiles.isEmpty) return null;
    final id = activeAiProfileId;
    if (id != null) {
      for (final p in aiProfiles) {
        if (p.id == id) return p;
      }
    }
    return aiProfiles.first;
  }

  String get aiApiKey => activeAiProfile?.apiKey.trim() ?? '';
  String get aiModel => activeAiProfile?.model.trim() ?? '';
  String get aiBaseUrl => activeAiProfile?.baseUrl.trim() ?? '';

  /// True when AI is on and the active profile has a key + model.
  bool get aiActive => aiEnabled && (activeAiProfile?.isReady ?? false);

  /// Provider hint from the active key (for request routing).
  String get aiProviderId {
    final key = aiApiKey;
    if (key.startsWith('AIza')) return 'gemini';
    if (key.isNotEmpty) return 'openai';
    final server = serverAiProvider ?? '';
    if (server == 'deepseek') return 'openai';
    return server;
  }

  /// Model id sent with requests / shown in UI (no vendor prefix).
  String get aiModelId {
    final custom = aiModel;
    if (custom.isNotEmpty) return custom;
    final provider = aiProviderId;
    if (provider == 'gemini') {
      return serverGeminiModel?.trim().isNotEmpty == true
          ? serverGeminiModel!.trim()
          : 'gemini-2.5-flash-lite';
    }
    if (provider == 'openai' || provider == 'deepseek') {
      return serverDeepseekModel?.trim().isNotEmpty == true
          ? serverDeepseekModel!.trim()
          : '';
    }
    return '';
  }

  /// Badges / composer: model id only.
  String get aiModelLabel {
    if (!aiActive) return '';
    return aiModelId;
  }

  /// Composer hint: plain when AI is off, model + # / #me tip when active.
  String get composerPlaceholder {
    if (!aiActive) return 'Message';
    return '$aiModelLabel · # shared · #me private';
  }

  ActiveCall? ringing;
  CallSession? callSession;

  /// When true, active call is a small floating bar so chat stays usable.
  bool callMinimized = false;

  /// Floating mini-call bar position (top-left); null → default bottom-right.
  Offset? miniCallOffset;

  /// Floating mini-call bar size.
  Size miniCallSize = const Size(480, 120);

  /// Held between Share click and call.accepted (Firefox transient activation).
  MediaStream? _pendingDisplayStream;

  /// Mic/camera opened on the call-icon click — reused on accept (no second prompt).
  MediaStream? _pendingLocalStream;

  /// Local mic/camera held while the outgoing ring UI is up (self-preview).
  MediaStream? get pendingLocalStream => _pendingLocalStream;

  /// User cancelled while invite was still awaiting server `call.ringing`.
  bool _cancelOutgoingWhenRinging = false;

  void setCallMinimized(bool value) {
    if (callMinimized == value) return;
    callMinimized = value;
    notifyCall();
    // Remounting RTCVideoView (mini ↔ full) needs a post-frame srcObject rebind
    // or the camera/remote video stays on a frozen/black frame — web and native.
    final session = callSession;
    if (session == null) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!identical(callSession, session)) return;
      session.rebindRenderers();
      wakeUiAfterMediaDialog();
    });
  }

  bool shouldAutoAllowControl(String userId) =>
      autoAllowControlUserIds.contains(userId);

  void rememberAutoAllowControl(String userId) {
    if (userId.isEmpty) return;
    if (autoAllowControlUserIds.add(userId)) notifyListeners();
  }

  void forgetAutoAllowControl(String userId) {
    if (autoAllowControlUserIds.remove(userId)) notifyListeners();
  }

  void setMiniCallOffset(Offset value) {
    miniCallOffset = value;
    // Intentionally does not notify — drag UI keeps local state; persist on end.
  }

  void setMiniCallSize(Size value) {
    miniCallSize = Size(
      value.width.clamp(320.0, 720.0),
      value.height.clamp(96.0, 520.0),
    );
    // Intentionally does not notify — resize UI keeps local state.
  }

  void commitMiniCallLayout({Offset? offset, Size? size}) {
    if (offset != null) miniCallOffset = offset;
    if (size != null) {
      miniCallSize = Size(
        size.width.clamp(320.0, 720.0),
        size.height.clamp(96.0, 520.0),
      );
    }
    notifyCall();
  }

  void resetMiniCallLayout() {
    miniCallOffset = null;
    miniCallSize = const Size(480, 120);
  }

  void _bump(ValueNotifier<int> tick) => tick.value++;

  bool _pauseInbox = false;
  bool _pauseChat = false;
  bool _pauseShell = false;
  bool _overlayResumeArmed = false;

  void _armOverlayResume() {
    if (_overlayResumeArmed) return;
    _overlayResumeArmed = true;
    UiOverlayPause.afterResume(() {
      _overlayResumeArmed = false;
      _flushOverlayPauses();
    });
  }

  void _flushOverlayPauses() {
    if (_pauseShell) {
      _pauseShell = false;
      _bump(shellTick);
    }
    if (_pauseInbox) {
      _pauseInbox = false;
      _bump(inboxTick);
      _syncDesktopTrayUnread();
    }
    if (_pauseChat) {
      _pauseChat = false;
      _bump(chatTick);
    }
  }

  int get totalUnreadCount {
    var n = 0;
    for (final c in conversations) {
      n += c.unreadCount;
    }
    return n;
  }

  /// Linux / Windows tray + Ubuntu dock badge from the same unread total.
  void _syncDesktopTrayUnread() {
    final count = totalUnreadCount;
    if (DesktopTray.isSupported) {
      unawaited(DesktopTray.setUnreadCount(count));
    }
    if (DesktopLauncherBadge.isSupported) {
      unawaited(DesktopLauncherBadge.setUnreadCount(count));
    }
  }

  void notifySession() {
    _bump(sessionTick);
    super.notifyListeners();
    _syncBrowserTabIndicator();
  }

  void notifyShell() {
    if (UiOverlayPause.active) {
      _pauseShell = true;
      _armOverlayResume();
      return;
    }
    _bump(shellTick);
    super.notifyListeners();
  }

  void notifyInbox() {
    // #region agent log
    agentDebugCountNotify('inbox');
    // #endregion
    // Tray lives outside Flutter overlays — keep the badge current even when
    // inbox UI rebuilds are paused.
    _syncDesktopTrayUnread();
    if (UiOverlayPause.active) {
      _pauseInbox = true;
      _armOverlayResume();
      return;
    }
    _bump(inboxTick);
    super.notifyListeners();
  }

  void notifyChat() {
    // #region agent log
    agentDebugCountNotify('chat');
    // #endregion
    if (UiOverlayPause.active) {
      _pauseChat = true;
      _armOverlayResume();
      return;
    }
    _bump(chatTick);
    super.notifyListeners();
  }

  void notifyTypingOnly() {
    // #region agent log
    agentDebugCountNotify('typing');
    // #endregion
    if (UiOverlayPause.active) return;
    _bump(typingTick);
  }

  void notifyCall() {
    // #region agent log
    agentDebugCountNotify('call');
    // #endregion
    _bump(callTick);
    super.notifyListeners();
    _syncBrowserTabIndicator();
  }

  void notifyChatAndInbox() {
    _syncDesktopTrayUnread();
    if (UiOverlayPause.active) {
      _pauseChat = true;
      _pauseInbox = true;
      _armOverlayResume();
      return;
    }
    _bump(chatTick);
    _bump(inboxTick);
    super.notifyListeners();
  }

  @override
  void notifyListeners() {
    // #region agent log
    agentDebugCountNotify('all');
    // #endregion
    _syncDesktopTrayUnread();
    if (UiOverlayPause.active) {
      _pauseInbox = true;
      _pauseChat = true;
      _pauseShell = true;
      _armOverlayResume();
      return;
    }
    // Default broad notify — prefer scoped helpers above when possible.
    _bump(inboxTick);
    _bump(chatTick);
    _bump(shellTick);
    _bump(callTick);
    _bump(sessionTick);
    super.notifyListeners();
    _syncBrowserTabIndicator();
  }

  void _syncBrowserTabIndicator() {
    final ring = ringing;
    if (ring != null) {
      final label = switch (ring.call.mode) {
        'screen' =>
          ring.phase == CallPhase.incoming
              ? 'Incoming screen share'
              : 'Starting screen share',
        'video' =>
          ring.phase == CallPhase.incoming ? 'Incoming video call' : 'Calling',
        _ => ring.phase == CallPhase.incoming ? 'Incoming call' : 'Calling',
      };
      setBrowserTabTitle('● $label — Privet');
      return;
    }
    final session = callSession;
    if (session != null) {
      final label = switch (session.call.mode) {
        'screen' when session.isSharingLocally => 'Sharing your screen',
        'screen' when session.peerSharingScreen => 'Watching screen share',
        'screen' => 'Screen call',
        'video' => 'Video call',
        _ => 'On a call',
      };
      setBrowserTabTitle('● $label — Privet');
      return;
    }
    setBrowserTabTitle(null);
  }

  void _flashDesktopWindowForCall() {
    unawaited(DesktopCallWindow.flashForIncomingCall());
  }

  ApiClient get api => _api;
  RealtimeClient get rt => _rt;

  Future<SharedPreferences> _prefs() async {
    return _prefsCache ??= await SharedPreferences.getInstance();
  }

  Future<void> bootstrap() async {
    _readInviteFromUrl();
    final prefs = await _prefs();
    _loadAiProfiles(prefs);
    aiEnabled = prefs.getBool('privet_ai_enabled') ?? false;
    soundEnabled = prefs.getBool('privet_sound_enabled') ?? true;
    messageSoundId = resolveMessageSoundId(
      prefs.getString('privet_message_sound_id'),
    );
    setActiveMessageSoundId(messageSoundId);
    unawaited(syncAndroidMessageChannelSound(messageSoundId));
    notificationsEnabled =
        prefs.getBool('privet_notifications_enabled') ?? true;
    autocompleteEnabled = prefs.getBool('privet_autocomplete_enabled') ?? true;
    greetingButtonEnabled =
        prefs.getBool('privet_greeting_button_enabled') ?? true;
    _loadContactGreetingNames(prefs);
    englishTrainerEnabled =
        prefs.getBool('privet_english_trainer_enabled') ?? false;
    trainerStats = TrainerStats.decode(
      prefs.getString('privet_english_trainer_stats'),
    );
    if (greetingButtonEnabled) {
      unawaited(GreetingPools.load());
    }
    autocorrectEnabled = prefs.getBool('privet_autocorrect_enabled') ?? true;
    terminalCursorEnabled = prefs.getBool('privet_terminal_cursor') ?? true;
    customShortcodes = decodeCustomShortcodes(
      prefs.getString('privet_custom_shortcodes'),
    );
    setCustomShortcodes(activeCustomShortcodePairs(customShortcodes));
    themeMode = _themeModeFromStorage(prefs.getString('privet_theme_mode'));
    weatherUnit = WeatherUnit.fromStorage(prefs.getString('privet_weather_unit'));
    weatherWindUnit = WeatherWindUnit.fromStorage(
      prefs.getString('privet_weather_wind_unit'),
    );
    weatherPressureUnit = WeatherPressureUnit.fromStorage(
      prefs.getString('privet_weather_pressure_unit'),
    );
    weatherPrecipUnit = WeatherPrecipUnit.fromStorage(
      prefs.getString('privet_weather_precip_unit'),
    );
    weatherPlace = WeatherService.decodePlace(
      prefs.getString('privet_weather_place'),
    );
    homeNewsPrefs = HomeNewsPrefs.fromJson(
      prefs.getString('privet_home_news_prefs'),
    );
    messageEntranceStyle = MessageEntranceStyle.fromStorage(
      prefs.getString('privet_message_entrance'),
    );
    chatWallpaperId = ChatWallpaperCatalog.byId(
      prefs.getString('privet_chat_wallpaper'),
    ).id;
    if (chatWallpaperId == ChatWallpaperCatalog.customId) {
      chatWallpaperCustomBytes = await loadCustomChatWallpaper();
      if (chatWallpaperCustomBytes == null ||
          chatWallpaperCustomBytes!.isEmpty) {
        chatWallpaperId = ChatWallpaperCatalog.noneId;
      }
    } else {
      chatWallpaperCustomBytes = await loadCustomChatWallpaper();
    }
    final accentValue = prefs.getInt('privet_accent');
    if (accentValue != null) accent = Color(accentValue);
    final storedAccentId = prefs.getString('privet_accent_id');
    final matched = PrivetTheme.optionFor(id: storedAccentId, seed: accent);
    accentId = matched.id;
    accent = matched.seed;
    final storedFontSize = prefs.getDouble('privet_chat_font_size');
    if (storedFontSize != null) {
      chatFontSize = storedFontSize.clamp(11.0, 24.0).toDouble();
    }
    final storedTaskFontSize = prefs.getDouble('privet_task_font_size');
    if (storedTaskFontSize != null) {
      taskFontSize = storedTaskFontSize.clamp(11.0, 24.0).toDouble();
    }
    chatFontFamily = prefs.getString('privet_chat_font_family') ?? '';
    _chatFontBeforeAccent = prefs.getString('privet_chat_font_before_accent');
    final storedExpanded = prefs.getString('privet_task_expanded');
    if (storedExpanded != null && storedExpanded.isNotEmpty) {
      try {
        final raw = (jsonDecode(storedExpanded) as List).cast<String>();
        _expandedTaskIds.addAll(raw);
      } catch (_) {
        // Corrupt/unreadable: ignore and default to collapsed.
      }
    }
    // Manual Profile preference wins. Otherwise one GPU check: capable (RTX)
    // keeps full animated Privet; software GL / weak boxes get cheap mode.
    await prefs.remove('privet_low_resource');
    final storedLow = prefs.getBool('privet_low_resource_user');
    if (storedLow != null) {
      lowResourceMode = storedLow;
      lowResourceAutoHint = false;
    } else {
      final cheap = await LowResourceAutoDetect.shouldEnableCheapMode();
      lowResourceMode = cheap;
      lowResourceAutoHint = cheap;
    }
    setPrivetLowResource(lowResourceMode);
    // Smooth-motion tier: capable GPU + display >= kSmoothMotionHz. A manual
    // Profile toggle wins; otherwise auto-detect once.
    final storedSmooth = prefs.getBool('privet_smooth_motion_user');
    if (storedSmooth != null) {
      smoothMotionMode = storedSmooth;
    } else {
      smoothMotionMode = await shouldEnableSmoothMotion();
    }
    setPrivetSmoothMotion(smoothMotionMode);
    // #region agent log
    final capable = await hasCapableGpu();
    final displayHz = await privetDisplayRefreshRate();
    agentDebugLog(
      hypothesisId: 'H3',
      location: 'state.dart:bootstrap',
      message: 'gpu/lowResource + smooth tier decision',
      data: {
        'storedLow': storedLow,
        'lowResourceMode': lowResourceMode,
        'lowResourceAutoHint': lowResourceAutoHint,
        'capableGpu': capable,
        'displayHz': displayHz,
        'storedSmooth': storedSmooth,
        'smoothMotionMode': smoothMotionMode,
      },
    );
    // #endregion
    LowResourceAutoDetect.cancel();
    aiScope = AiUsageScopeX.fromStorage(prefs.getString('privet_ai_scope'));
    if (aiEnabled && !aiActive) {
      aiEnabled = false;
    }
    final token = prefs.getString('privet_token');
    if (token != null) {
      _api.token = token;
      try {
        user = await _api.me();
        await _rt.connect(token);
        await refreshInbox();
        unawaited(refreshAiStatus());
        unawaited(_onMobileSessionStarted());
        unawaited(refreshBlocked());
        // Already signed in + opened someone's invite link → open their DM.
        if (pendingInviteHandle != null) {
          await _openInviteDm(pendingInviteHandle!);
          clearPendingInvite();
        }
      } catch (_) {
        await logout();
      }
    } else if (pendingInviteHandle != null) {
      unawaited(loadInvitePreview(pendingInviteHandle!));
    }
    booting = false;
    notifySession();
  }

  Future<void> setSoundEnabled(bool value) async {
    soundEnabled = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setBool('privet_sound_enabled', value);
  }

  Future<void> setMessageSoundId(String id) async {
    messageSoundId = resolveMessageSoundId(id);
    setActiveMessageSoundId(messageSoundId);
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_message_sound_id', messageSoundId);
    // Prefs first so native reads the new id, then recreate the OS channel.
    unawaited(syncAndroidMessageChannelSound(messageSoundId));
  }

  Future<void> setNotificationsEnabled(bool value) async {
    notificationsEnabled = value;
    notifySession();
    if (value) unawaited(ensureNotificationPermission());
    final prefs = await _prefs();
    await prefs.setBool('privet_notifications_enabled', value);
  }

  Future<void> setAutocompleteEnabled(bool value) async {
    autocompleteEnabled = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setBool('privet_autocomplete_enabled', value);
  }

  Future<void> setGreetingButtonEnabled(bool value) async {
    if (greetingButtonEnabled == value) return;
    greetingButtonEnabled = value;
    notifySession();
    _bump(chatTick);
    if (value) unawaited(GreetingPools.load());
    final prefs = await _prefs();
    await prefs.setBool('privet_greeting_button_enabled', value);
  }

  bool get trainerAiAvailable => aiActive || serverAiConfigured;

  Future<void> setEnglishTrainerEnabled(bool value) async {
    if (englishTrainerEnabled == value) return;
    englishTrainerEnabled = value;
    notifySession();
    _bump(chatTick);
    final prefs = await _prefs();
    await prefs.setBool('privet_english_trainer_enabled', value);
  }

  Future<void> _saveTrainerStats() async {
    final prefs = await _prefs();
    await prefs.setString(
      'privet_english_trainer_stats',
      trainerStats.encode(),
    );
  }

  Future<String> _trainerAi(String input) async {
    final chatId = activeConversationId;
    if (chatId == null) throw StateError('Open a chat first');
    if (!trainerAiAvailable) {
      throw StateError(
        'AI is not configured. Add a DeepSeek key in Profile & settings.',
      );
    }
    try {
      final res = await _api.aiChat(
        chatId,
        input: input,
        apiKey: aiApiKey.isEmpty ? null : aiApiKey,
        model: aiModel.trim().isEmpty ? null : aiModel.trim(),
        baseUrl: aiBaseUrl.isEmpty ? null : aiBaseUrl,
      );
      return (res['text'] as String?) ?? '';
    } on ApiException catch (e) {
      final msg = e.message;
      if (msg.toLowerCase().contains('empty text') ||
          msg.toLowerCase().contains('empty-handed')) {
        throw StateError('Coach came back empty-handed — try again');
      }
      throw StateError(msg);
    }
  }

  /// Pre-send grammar check. Throws [StateError] with a user-facing message.
  Future<TrainerCheck> checkEnglish(String text) async {
    final raw = await _trainerAi('# english-check\n$text');
    if (raw.trim().isEmpty) {
      throw StateError('Coach came back empty-handed — try again');
    }
    final check = TrainerCheck.parse(text, raw);
    if (check == null) {
      throw StateError('The coach mumbled something unreadable');
    }
    return check;
  }

  Future<TrainerReward> recordTrainerCheck(
    TrainerCheck check, {
    bool retry = false,
  }) async {
    final reward = trainerStats.recordCheck(check, retry: retry);
    notifySession();
    await _saveTrainerStats();
    return reward;
  }

  Future<int> recordTrainerOutcome(TrainerOutcome outcome) async {
    final xp = trainerStats.recordOutcome(outcome);
    if (xp > 0) {
      notifySession();
      await _saveTrainerStats();
    }
    return xp;
  }

  /// "Review my English level" — CEFR grade from recent checked messages.
  Future<TrainerLevelReport> reviewEnglishLevel() async {
    if (trainerStats.samples.length < TrainerStats.minSamplesForReview) {
      throw StateError(
        'Send at least ${TrainerStats.minSamplesForReview} English messages '
        'with the trainer on first',
      );
    }
    final raw = await _trainerAi(
      '# english-level\n${trainerStats.levelReviewPayload()}',
    );
    final report = TrainerLevelReport.parse(raw);
    if (report == null) {
      throw StateError('The coach lost the grading sheet — try again');
    }
    trainerStats.recordReport(report);
    notifySession();
    await _saveTrainerStats();
    return report;
  }

  Future<void> resetTrainerStats() async {
    trainerStats = TrainerStats();
    notifySession();
    await _saveTrainerStats();
  }

  /// First token of a display name ("Alex Kim" → "Alex").
  static String? greetingFirstName(String? displayName) {
    final raw = displayName?.trim() ?? '';
    if (raw.isEmpty) return null;
    final first = raw.split(RegExp(r'\s+')).first.trim();
    return first.isEmpty ? null : first;
  }

  void _loadContactGreetingNames(SharedPreferences prefs) {
    _contactGreetingNames.clear();
    final raw = prefs.getString('privet_contact_greeting_names');
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final e in decoded.entries) {
        final key = e.key.toString().trim();
        final value = e.value?.toString().trim() ?? '';
        if (key.isEmpty || value.isEmpty) continue;
        _contactGreetingNames[key] = value;
      }
    } catch (_) {
      // Corrupt prefs: start empty.
    }
  }

  Future<void> _persistContactGreetingNames() async {
    final prefs = await _prefs();
    if (_contactGreetingNames.isEmpty) {
      await prefs.remove('privet_contact_greeting_names');
      return;
    }
    await prefs.setString(
      'privet_contact_greeting_names',
      jsonEncode(_contactGreetingNames),
    );
  }

  /// Local greeting name for [userId], or null if unset.
  String? contactGreetingName(String? userId) {
    if (userId == null || userId.isEmpty) return null;
    final name = _contactGreetingNames[userId]?.trim();
    return (name == null || name.isEmpty) ? null : name;
  }

  /// Set or clear the local greeting name for [userId] (visible only to you).
  Future<void> setContactGreetingName(String userId, String? name) async {
    final id = userId.trim();
    if (id.isEmpty) return;
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty) {
      if (!_contactGreetingNames.containsKey(id)) return;
      _contactGreetingNames.remove(id);
    } else {
      final next = trimmed.length > 48 ? trimmed.substring(0, 48) : trimmed;
      if (_contactGreetingNames[id] == next) return;
      _contactGreetingNames[id] = next;
    }
    _bump(chatTick);
    super.notifyListeners();
    await _persistContactGreetingNames();
  }

  /// Name the Hi button should address: local alias, else peer display name.
  String? greetingNameForPeer({String? userId, String? displayName}) {
    final alias = contactGreetingName(userId);
    if (alias != null) return greetingFirstName(alias) ?? alias;
    return greetingFirstName(displayName);
  }

  /// Whether the greeting bar should appear. Only the settings toggle; skip
  /// (✕) turns it off until the user enables it again.
  bool shouldShowGreetingButton() => greetingButtonEnabled;

  /// Generate a greeting draft. Offline styles use baked quote pools; [GreetingStyle.ai]
  /// asks the model using recent chat context. Does not post a bubble.
  Future<String?> generateGreetingDraft({
    required bool isGroup,
    String? peerDisplayName,
    String? peerUserId,
    GreetingStyle style = GreetingStyle.sayHi,
    String? philosopher,
    String? jokeCategory,
    String? englishCategory,
  }) async {
    final chatId = activeConversationId;
    if (chatId == null) return null;

    final first = isGroup
        ? null
        : greetingNameForPeer(userId: peerUserId, displayName: peerDisplayName);
    final resolved = style.resolve();
    final recentKey = switch (resolved) {
      GreetingStyle.philosophy =>
        '${resolved.id}|${(philosopher ?? '').trim().toLowerCase()}',
      GreetingStyle.joke =>
        '${resolved.id}|${(jokeCategory ?? '').trim().toLowerCase()}',
      GreetingStyle.english =>
        '${resolved.id}|${(englishCategory ?? '').trim().toLowerCase()}',
      _ => resolved.id,
    };
    final recent = List<String>.from(
      _recentGreetingDrafts[recentKey] ?? const [],
    );

    if (resolved.isLocal) {
      try {
        final pools = await GreetingPools.load();
        final pickedPhil = resolved == GreetingStyle.philosophy
            ? (philosopher?.trim().isNotEmpty == true
                  ? philosopher!.trim()
                  : GreetingStyleX.pickPhilosopher())
            : null;
        final pickedJoke = resolved == GreetingStyle.joke
            ? (jokeCategory?.trim().isNotEmpty == true
                  ? jokeCategory!.trim().toLowerCase()
                  : null) // null = any type
            : null;
        final pickedEnglish = resolved == GreetingStyle.english
            ? (englishCategory?.trim().isNotEmpty == true
                  ? englishCategory!.trim().toLowerCase()
                  : null) // null = any mode
            : null;
        final text = pools
            .compose(
              style: resolved,
              firstName: first,
              philosopher: pickedPhil,
              jokeCategory: pickedJoke,
              englishCategory: pickedEnglish,
              avoid: recent,
            )
            .trim();
        if (text.isEmpty) {
          setError('Greeting pool was empty — try another style.');
          return null;
        }
        _rememberGreetingDraft(recentKey, text);
        return text;
      } catch (e) {
        setError(e.toString());
        return null;
      }
    }

    // AI path — short encouraging draft from recent chat (server: # greet-draft).
    if (!aiActive && !serverAiConfigured) {
      setError(
        'AI is not configured. Add a DeepSeek key in Profile & settings, '
        'or ask an admin to enable server AI.',
      );
      return null;
    }
    final input = (first != null && first.isNotEmpty)
        ? '# greet-draft $first'
        : '# greet-draft';
    try {
      final res = await _api.aiChat(
        chatId,
        input: input,
        apiKey: aiApiKey.isEmpty ? null : aiApiKey,
        model: aiModel.trim().isEmpty ? null : aiModel.trim(),
        baseUrl: aiBaseUrl.isEmpty ? null : aiBaseUrl,
      );
      var text = (res['text'] as String?)?.trim() ?? '';
      if (text.isEmpty) {
        setError('Greeting came back empty — try again.');
        return null;
      }
      // Strip accidental wrapping quotes.
      if (text.length >= 2) {
        final a = text[0];
        final b = text[text.length - 1];
        if ((a == '"' && b == '"') || (a == "'" && b == "'")) {
          text = text.substring(1, text.length - 1).trim();
        }
      }
      _rememberGreetingDraft(recentKey, text);
      return text;
    } catch (e) {
      final err = e is ApiException ? e.message : e.toString();
      setError(err);
      return null;
    }
  }

  void _rememberGreetingDraft(String key, String text) {
    final bucket = _recentGreetingDrafts.putIfAbsent(key, () => []);
    bucket.remove(text);
    bucket.add(text);
    while (bucket.length > _maxRecentGreetingDrafts) {
      bucket.removeAt(0);
    }
  }

  Future<void> setAutocorrectEnabled(bool value) async {
    autocorrectEnabled = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setBool('privet_autocorrect_enabled', value);
  }

  Future<void> setTerminalCursorEnabled(bool value) async {
    if (terminalCursorEnabled == value) return;
    terminalCursorEnabled = value;
    _bump(sessionTick);
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setBool('privet_terminal_cursor', value);
  }

  Future<void> setCustomShortcodesList(List<CustomShortcode> next) async {
    customShortcodes = List<CustomShortcode>.unmodifiable(
      next.take(kCustomShortcodeSlots).toList(),
    );
    setCustomShortcodes(activeCustomShortcodePairs(customShortcodes));
    notifySession();
    final prefs = await _prefs();
    await prefs.setString(
      'privet_custom_shortcodes',
      encodeCustomShortcodes(customShortcodes),
    );
  }

  Future<void> setLowResourceMode(bool value, {bool auto = false}) async {
    if (lowResourceMode == value) return;
    lowResourceMode = value;
    setPrivetLowResource(value);
    if (auto && value) lowResourceAutoHint = true;
    if (!value) lowResourceAutoHint = false;
    LowResourceAutoDetect.cancel();
    // sessionTick rebuilds MaterialApp (theme + MediaQuery.disableAnimations).
    // Also bump pane ticks: chat/inbox listen only to those, and may be sitting
    // behind a Profile sheet where parent rebuilds alone left emoji/controllers
    // mid-animation — that felt like "Low RAM & CPU sometimes works".
    _bump(sessionTick);
    _bump(shellTick);
    _bump(inboxTick);
    _bump(chatTick);
    super.notifyListeners();
    _syncBrowserTabIndicator();
    final prefs = await _prefs();
    await prefs.remove('privet_low_resource');
    // Persist only explicit user choice — auto GPU probe re-runs next launch.
    if (!auto) {
      await prefs.setBool('privet_low_resource_user', value);
    }
  }

  void clearLowResourceAutoHint() {
    if (!lowResourceAutoHint) return;
    lowResourceAutoHint = false;
    notifySession();
  }

  Future<void> setSmoothMotionMode(bool value) async {
    if (smoothMotionMode == value) return;
    smoothMotionMode = value;
    setPrivetSmoothMotion(value);
    _bump(sessionTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setBool('privet_smooth_motion_user', value);
  }

  /// Re-run auto-detection for the smooth-motion tier (GPU + display rate).
  Future<void> refreshSmoothMotionMode() async {
    final value = await shouldEnableSmoothMotion();
    smoothMotionMode = value;
    setPrivetSmoothMotion(value);
    final prefs = await _prefs();
    await prefs.remove('privet_smooth_motion_user');
    _bump(sessionTick);
    super.notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode value) async {
    themeMode = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_theme_mode', value.name);
  }

  Future<void> setWeatherUnit(WeatherUnit value) async {
    if (weatherUnit == value) return;
    weatherUnit = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_weather_unit', value.storage);
  }

  Future<void> setWeatherWindUnit(WeatherWindUnit value) async {
    if (weatherWindUnit == value) return;
    weatherWindUnit = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_weather_wind_unit', value.storage);
  }

  Future<void> setWeatherPressureUnit(WeatherPressureUnit value) async {
    if (weatherPressureUnit == value) return;
    weatherPressureUnit = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_weather_pressure_unit', value.storage);
  }

  Future<void> setWeatherPrecipUnit(WeatherPrecipUnit value) async {
    if (weatherPrecipUnit == value) return;
    weatherPrecipUnit = value;
    notifySession();
    final prefs = await _prefs();
    await prefs.setString('privet_weather_precip_unit', value.storage);
  }

  Future<void> setWeatherPlace(WeatherPlace? value) async {
    final prev = weatherPlace;
    if (prev != null &&
        value != null &&
        prev.latitude == value.latitude &&
        prev.longitude == value.longitude &&
        prev.name == value.name &&
        prev.country == value.country &&
        prev.fromIp == value.fromIp) {
      return;
    }
    weatherPlace = value;
    notifySession();
    final prefs = await _prefs();
    if (value == null) {
      await prefs.remove('privet_weather_place');
    } else {
      await prefs.setString('privet_weather_place', jsonEncode(value.toJson()));
    }
  }

  Future<void> _persistHomeNewsPrefs() async {
    final prefs = await _prefs();
    await prefs.setString(
      'privet_home_news_prefs',
      jsonEncode(homeNewsPrefs.toJson()),
    );
  }

  Future<void> recordHomeNewsOpen(HomeNewsItem item) async {
    homeNewsPrefs = HomeNewsService.applyOpen(homeNewsPrefs, item);
    await _persistHomeNewsPrefs();
  }

  Future<void> recordHomeNewsLike(HomeNewsItem item) async {
    homeNewsPrefs = HomeNewsService.applyLike(homeNewsPrefs, item);
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> recordHomeNewsHide(HomeNewsItem item) async {
    homeNewsPrefs = HomeNewsService.applyHide(homeNewsPrefs, item);
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> setHomeNewsSelectedTag(String? tagId) async {
    final next = tagId?.trim();
    final normalized =
        (next == null || next.isEmpty || next == 'forYou') ? null : next;
    if (homeNewsPrefs.selectedTagId == normalized) return;
    homeNewsPrefs = homeNewsPrefs.copyWith(selectedTagId: normalized);
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> addHomeNewsTag(String label) async {
    final tag = HomeNewsTag.custom(label);
    if (tag.label.isEmpty) return;
    if (homeNewsPrefs.activeTagIds.contains(tag.id)) {
      await setHomeNewsSelectedTag(tag.id);
      return;
    }
    homeNewsPrefs = homeNewsPrefs.copyWith(
      activeTagIds: [...homeNewsPrefs.activeTagIds, tag.id],
      customTagLabels: {
        ...homeNewsPrefs.customTagLabels,
        tag.id: tag.label,
      },
      selectedTagId: tag.id,
    );
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> addHomeNewsBuiltInTag(String tagId) async {
    final tag = HomeNewsTag.builtIn(tagId);
    if (tag == null) return;
    if (homeNewsPrefs.activeTagIds.contains(tag.id)) {
      await setHomeNewsSelectedTag(tag.id);
      return;
    }
    homeNewsPrefs = homeNewsPrefs.copyWith(
      activeTagIds: [...homeNewsPrefs.activeTagIds, tag.id],
      selectedTagId: tag.id,
    );
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> removeHomeNewsTag(String tagId) async {
    final nextIds =
        homeNewsPrefs.activeTagIds.where((id) => id != tagId).toList();
    if (nextIds.length == homeNewsPrefs.activeTagIds.length) return;
    final custom = Map<String, String>.from(homeNewsPrefs.customTagLabels)
      ..remove(tagId);
    final selected =
        homeNewsPrefs.selectedTagId == tagId ? null : homeNewsPrefs.selectedTagId;
    homeNewsPrefs = homeNewsPrefs.copyWith(
      activeTagIds: nextIds.isEmpty
          ? List<String>.from(HomeNewsTag.defaultActiveIds)
          : nextIds,
      customTagLabels: custom,
      selectedTagId: selected,
    );
    notifySession();
    await _persistHomeNewsPrefs();
  }

  Future<void> setHomeNewsOutletEnabled({
    required List<String> feedIds,
    required bool enabled,
  }) async {
    if (feedIds.isEmpty) return;
    final next = Set<String>.from(homeNewsPrefs.disabledFeedIds);
    if (enabled) {
      next.removeAll(feedIds);
    } else {
      next.addAll(feedIds);
    }
    if (next.length == homeNewsPrefs.disabledFeedIds.length &&
        next.containsAll(homeNewsPrefs.disabledFeedIds)) {
      return;
    }
    homeNewsPrefs = homeNewsPrefs.copyWith(disabledFeedIds: next);
    notifySession();
    await _persistHomeNewsPrefs();
    unawaited(HomeNewsService.clearCache());
  }

  Future<bool> addHomeNewsCustomFeed({
    required String name,
    required String url,
  }) async {
    final cleanName = name.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (cleanName.isEmpty || !isPlausibleFeedUrl(url)) return false;
    final feed = HomeNewsCustomFeed.create(source: cleanName, url: url);
    final exists = homeNewsPrefs.customFeeds.any(
      (e) =>
          e.url.toLowerCase() == feed.url.toLowerCase() ||
          e.source.toLowerCase() == feed.source.toLowerCase(),
    );
    if (exists) return false;
    homeNewsPrefs = homeNewsPrefs.copyWith(
      customFeeds: [...homeNewsPrefs.customFeeds, feed],
    );
    notifySession();
    await _persistHomeNewsPrefs();
    unawaited(HomeNewsService.clearCache());
    return true;
  }

  Future<void> removeHomeNewsCustomFeed(String feedId) async {
    final next = homeNewsPrefs.customFeeds
        .where((e) => e.id != feedId)
        .toList(growable: false);
    if (next.length == homeNewsPrefs.customFeeds.length) return;
    homeNewsPrefs = homeNewsPrefs.copyWith(customFeeds: next);
    notifySession();
    await _persistHomeNewsPrefs();
    unawaited(HomeNewsService.clearCache());
  }

  Future<void> setMessageEntranceStyle(MessageEntranceStyle value) async {
    if (messageEntranceStyle == value) return;
    messageEntranceStyle = value;
    _bump(sessionTick);
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setString('privet_message_entrance', value.id);
  }

  Future<void> setChatWallpaper(String id) async {
    final next = ChatWallpaperCatalog.byId(id);
    if (next.kind == ChatWallpaperKind.custom &&
        (chatWallpaperCustomBytes == null ||
            chatWallpaperCustomBytes!.isEmpty)) {
      return;
    }
    chatWallpaperId = next.id;
    _bump(sessionTick);
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setString('privet_chat_wallpaper', chatWallpaperId);
  }

  Future<void> setCustomChatWallpaper(Uint8List bytes) async {
    if (bytes.isEmpty) return;
    chatWallpaperCustomBytes = bytes;
    chatWallpaperId = ChatWallpaperCatalog.customId;
    _bump(sessionTick);
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setString('privet_chat_wallpaper', chatWallpaperId);
    await saveCustomChatWallpaper(bytes);
  }

  Future<void> setAccent(Color value) async {
    final matched = PrivetTheme.optionFor(seed: value);
    await setAccentOption(matched);
  }

  Brightness _brightnessForAccent() {
    switch (themeMode) {
      case ThemeMode.light:
        return Brightness.light;
      case ThemeMode.dark:
        return Brightness.dark;
      case ThemeMode.system:
        return PlatformDispatcher.instance.platformBrightness;
    }
  }

  Future<void> setAccentOption(AccentOption option) async {
    final previous = PrivetTheme.optionFor(id: accentId, seed: accent);
    final prevForced = _forcedFontForStyle(previous.style);

    accent = option.seed;
    accentId = option.id;

    // Apply palette immediately (don't wait for MaterialApp rebuild) so chrome
    // listening to PrivetTheme.revision repaints under the profile sheet.
    PrivetTheme.apply(
      brightness: _brightnessForAccent(),
      accent: accent,
      style: option.style,
    );
    PrivetTheme.bumpRevision();

    // Hacker → Courier New; tape → Garamond. Remember the prior face and
    // restore it when leaving a forced accent (ubuntu → hacker → yellow
    // lands back on ubuntu).
    final nextForced = _forcedFontForStyle(option.style);
    if (nextForced != null) {
      if (prevForced == null) {
        _chatFontBeforeAccent = chatFontFamily;
      }
      chatFontFamily = nextForced;
    } else if (prevForced != null) {
      chatFontFamily = _chatFontBeforeAccent ?? '';
      _chatFontBeforeAccent = null;
    }

    // Force every pane to rebuild even while UiOverlayPause holds notifyShell.
    _pauseShell = false;
    _pauseInbox = false;
    _pauseChat = false;
    _bump(sessionTick);
    _bump(shellTick);
    _bump(inboxTick);
    _bump(chatTick);
    super.notifyListeners();
    _syncBrowserTabIndicator();

    final prefs = await _prefs();
    await prefs.setInt('privet_accent', option.seed.toARGB32());
    await prefs.setString('privet_accent_id', option.id);
    if (chatFontFamily.isEmpty) {
      await prefs.remove('privet_chat_font_family');
    } else {
      await prefs.setString('privet_chat_font_family', chatFontFamily);
    }
    if (_chatFontBeforeAccent == null) {
      await prefs.remove('privet_chat_font_before_accent');
    } else {
      await prefs.setString(
        'privet_chat_font_before_accent',
        _chatFontBeforeAccent!,
      );
    }
  }

  static String? _forcedFontForStyle(AccentStyle style) => switch (style) {
    AccentStyle.hacker => 'courier',
    AccentStyle.tape => 'garamond',
    _ => null,
  };

  /// Clamps [value] to the 11–24 px range and rebuilds the open chat.
  /// Ctrl+scroll and the Profile slider both call this; prefs persist it.
  Future<void> setChatFontSize(double value) async {
    final next = value.clamp(11.0, 24.0).toDouble();
    if (chatFontSize == next) return;
    chatFontSize = next;
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setDouble('privet_chat_font_size', next);
  }

  /// Clamps [value] to the 11–24 px range and rebuilds the open task pane.
  /// Ctrl+scroll over the Tasks pane calls this; stored independently of the
  /// chat font size so task text never follows chat zoom.
  Future<void> setTaskFontSize(double value) async {
    final next = value.clamp(11.0, 24.0).toDouble();
    if (taskFontSize == next) return;
    taskFontSize = next;
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    await prefs.setDouble('privet_task_font_size', next);
  }

  /// Persists the default message font family ('' = Default) and rebuilds the
  /// open chat so bubbles pick it up immediately.
  Future<void> setChatFontFamily(String value) async {
    final next = value.trim();
    if (chatFontFamily == next) return;
    chatFontFamily = next;
    _bump(chatTick);
    super.notifyListeners();
    final prefs = await _prefs();
    if (next.isEmpty) {
      await prefs.remove('privet_chat_font_family');
    } else {
      await prefs.setString('privet_chat_font_family', next);
    }
  }

  static ThemeMode _themeModeFromStorage(String? raw) {
    switch (raw) {
      case 'light':
        return ThemeMode.light;
      case 'system':
        return ThemeMode.system;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.dark;
    }
  }

  void _readInviteFromUrl() {
    // Use window.location on web — Uri.base follows <base href> and drops ?invite=.
    final invite = currentPageUri().queryParameters['invite']
        ?.trim()
        .toLowerCase();
    if (invite != null && invite.isNotEmpty) {
      pendingInviteHandle = invite;
    }
  }

  /// Shareable invite URL for the current user (one-click join + DM).
  String? inviteLink() {
    final me = user;
    if (me == null) return null;
    // Prefer the live page origin on web. Native desktop Uri.base is file:// —
    // Uri.origin throws for non-http(s), which used to kill Copy invite on Linux.
    final base = httpOrigin(currentPageUri()) ?? _api.baseUrl;
    // Chat lives under /app/ after the landing split; root / is marketing only.
    return '$base/app/?invite=${Uri.encodeComponent(me.handle)}';
  }

  Future<void> loadInvitePreview(String handle) async {
    try {
      invitePreview = await _api.inviteInfo(handle);
      notifyListeners();
    } catch (_) {
      invitePreview = null;
      notifyListeners();
    }
  }

  void clearPendingInvite() {
    pendingInviteHandle = null;
    invitePreview = null;
    notifyListeners();
  }

  /// Extract invite handle from a pasted URL (`?invite=…`) or bare `@handle`.
  static String? parseInviteHandle(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    if (uri != null && uri.hasScheme) {
      final fromQuery = uri.queryParameters['invite']?.trim().toLowerCase();
      if (fromQuery != null && fromQuery.isNotEmpty) return fromQuery;
    }
    // Also accept `…/?invite=foo` pasted without a scheme.
    final match = RegExp(
      r'[?&]invite=([^&\s#]+)',
      caseSensitive: false,
    ).firstMatch(text);
    if (match != null) {
      return Uri.decodeComponent(match.group(1)!).trim().toLowerCase();
    }
    var handle = text;
    if (handle.startsWith('@')) handle = handle.substring(1);
    handle = handle.trim().toLowerCase();
    if (handle.isEmpty) return null;
    return handle;
  }

  /// Paste invite link / @handle → open DM with that user.
  Future<void> openInviteFromPaste(String raw) async {
    final handle = parseInviteHandle(raw);
    if (handle == null || handle.isEmpty) {
      throw ApiException(400, 'Paste an invite link or @handle');
    }
    await _openInviteDm(handle, throwOnMiss: true);
  }

  Future<void> _openInviteDm(String handle, {bool throwOnMiss = false}) async {
    try {
      PrivetUser? peer;
      for (final u in directory) {
        if (u.handle.toLowerCase() == handle.toLowerCase()) {
          peer = u;
          break;
        }
      }
      // Directory can lag or omit users — resolve via public invite preview.
      if (peer == null) {
        final info = await _api.inviteInfo(handle);
        final id = info['id'] as String?;
        if (id == null || id.isEmpty) {
          if (throwOnMiss) throw ApiException(404, 'Invite not found');
          return;
        }
        peer = PrivetUser(
          id: id,
          handle: (info['handle'] as String?) ?? handle,
          displayName: (info['displayName'] as String?) ?? handle,
          avatarHue: (info['avatarHue'] as num?)?.toInt() ?? 160,
          avatarUrl: info['avatarUrl'] as String?,
        );
      }
      if (peer.id == user?.id) {
        if (throwOnMiss) throw ApiException(400, 'That’s your own invite');
        return;
      }
      await openDm(peer);
    } catch (e) {
      if (throwOnMiss) rethrow;
      // Invite target missing / blocked — ignore on auto-open.
    }
  }

  Future<void> _finishPendingInvite() async {
    final invite = pendingInviteHandle;
    if (invite == null || invite.isEmpty) return;
    await _openInviteDm(invite);
    clearPendingInvite();
  }

  void _loadAiProfiles(SharedPreferences prefs) {
    final raw = prefs.getString('privet_ai_profiles');
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          aiProfiles = list
              .whereType<Map>()
              .map((e) => AiProfile.fromJson(Map<String, dynamic>.from(e)))
              .where((p) => p.id.isNotEmpty)
              .map((p) {
                // Pre–base-URL profiles assumed DeepSeek's OpenAI-compatible host.
                if (!p.isGeminiKey &&
                    p.apiKey.trim().isNotEmpty &&
                    p.baseUrl.trim().isEmpty) {
                  p.baseUrl = 'https://api.deepseek.com';
                }
                return p;
              })
              .toList();
        }
      } catch (_) {
        aiProfiles = [];
      }
    }
    // Migrate legacy single key/model.
    if (aiProfiles.isEmpty) {
      final legacyKey = prefs.getString('privet_ai_api_key')?.trim() ?? '';
      final legacyModel = prefs.getString('privet_ai_model')?.trim() ?? '';
      if (legacyKey.isNotEmpty) {
        aiProfiles = [
          AiProfile(
            id: _uuid.v4(),
            apiKey: legacyKey,
            model: legacyModel.isNotEmpty ? legacyModel : '',
            baseUrl: legacyKey.startsWith('AIza')
                ? ''
                : 'https://api.deepseek.com',
          ),
        ];
      }
    }
    activeAiProfileId = prefs.getString('privet_ai_active_id');
    if (activeAiProfileId != null &&
        !aiProfiles.any((p) => p.id == activeAiProfileId)) {
      activeAiProfileId = aiProfiles.isEmpty ? null : aiProfiles.first.id;
    } else if (activeAiProfileId == null && aiProfiles.isNotEmpty) {
      activeAiProfileId = aiProfiles.first.id;
    }
  }

  Future<void> _persistAiProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'privet_ai_profiles',
      jsonEncode(aiProfiles.map((p) => p.toJson()).toList()),
    );
    if (activeAiProfileId == null || activeAiProfileId!.isEmpty) {
      await prefs.remove('privet_ai_active_id');
    } else {
      await prefs.setString('privet_ai_active_id', activeAiProfileId!);
    }
    // Keep legacy keys in sync for older builds.
    final active = activeAiProfile;
    if (active == null || active.apiKey.trim().isEmpty) {
      await prefs.remove('privet_ai_api_key');
      await prefs.remove('privet_ai_model');
    } else {
      await prefs.setString('privet_ai_api_key', active.apiKey.trim());
      await prefs.setString('privet_ai_model', active.model.trim());
    }
  }

  Future<void> setActiveAiProfile(String id) async {
    if (!aiProfiles.any((p) => p.id == id)) return;
    activeAiProfileId = id;
    await _persistAiProfiles();
    notifyListeners();
  }

  Future<AiProfile> upsertAiProfile({
    String? id,
    required String apiKey,
    required String model,
    String baseUrl = '',
  }) async {
    final key = apiKey.trim();
    final mod = model.trim();
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (key.isEmpty) {
      throw StateError('API key is required');
    }
    if (mod.isEmpty) {
      throw StateError('Model id is required');
    }
    final isGemini = key.startsWith('AIza');
    if (!isGemini && base.isEmpty) {
      throw StateError('Base URL is required for OpenAI-compatible providers');
    }
    final existingId = id;
    if (existingId != null) {
      final idx = aiProfiles.indexWhere((p) => p.id == existingId);
      if (idx >= 0) {
        aiProfiles[idx].apiKey = key;
        aiProfiles[idx].model = mod;
        aiProfiles[idx].baseUrl = isGemini ? '' : base;
        await _persistAiProfiles();
        notifyListeners();
        return aiProfiles[idx];
      }
    }
    final profile = AiProfile(
      id: _uuid.v4(),
      apiKey: key,
      model: mod,
      baseUrl: isGemini ? '' : base,
    );
    aiProfiles = [...aiProfiles, profile];
    activeAiProfileId ??= profile.id;
    await _persistAiProfiles();
    notifyListeners();
    return profile;
  }

  Future<void> deleteAiProfile(String id) async {
    aiProfiles = aiProfiles.where((p) => p.id != id).toList();
    if (activeAiProfileId == id) {
      activeAiProfileId = aiProfiles.isEmpty ? null : aiProfiles.first.id;
    }
    if (aiProfiles.isEmpty && aiEnabled) {
      aiEnabled = false;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('privet_ai_enabled', false);
    }
    await _persistAiProfiles();
    notifyListeners();
  }

  Future<void> setAiEnabled(bool enabled) async {
    if (enabled && !(activeAiProfile?.isReady ?? false)) {
      throw StateError(
        'Add an AI (key + model, and base URL if needed) before enabling',
      );
    }
    aiEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('privet_ai_enabled', enabled);
    notifyListeners();
  }

  Future<void> setAiScope(AiUsageScope scope) async {
    aiScope = scope;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('privet_ai_scope', scope.storageValue);
    notifyListeners();
  }

  Future<void> refreshAiStatus() async {
    try {
      final data = await _api.aiStatus();
      serverAiConfigured = data['configured'] == true;
      serverGeminiConfigured = data['gemini'] == true;
      final p = data['activeProvider']?.toString();
      serverAiProvider = (p == null || p.isEmpty) ? null : p;
      final dm = data['deepseekModel']?.toString();
      serverDeepseekModel = (dm == null || dm.isEmpty) ? null : dm;
      final gm = data['geminiModel']?.toString();
      serverGeminiModel = (gm == null || gm.isEmpty) ? null : gm;
      notifyListeners();
    } catch (_) {
      // Keep last known status.
    }
  }

  /// Speech-to-text for a staged voice draft.
  /// Linux: local Whisper tiny first (no quota), then Gemini fallback.
  Future<String> transcribeVoice({
    required List<int> bytes,
    required String filename,
    required String mimeType,
  }) async {
    final local = await transcribeLocally(
      bytes: bytes,
      filename: filename,
      mimeType: mimeType,
    );
    if (local != null) {
      // Empty string = silence; still counts as a successful local pass.
      return local;
    }

    final userKey = aiApiKey;
    final useUserGemini = userKey.startsWith('AIza');
    if (!useUserGemini && !serverGeminiConfigured) {
      throw StateError(
        'Speech-to-text needs local Whisper or Gemini — install Whisper via build-linux, or paste a Gemini key in Profile',
      );
    }
    try {
      // Omit model when using the server key so STT can pick gemini-2.5-flash
      // (flash-lite is too unreliable on short desktop WAV clips).
      return await _api.transcribeAudio(
        bytes: bytes,
        filename: filename,
        mimeType: mimeType,
        apiKey: useUserGemini ? userKey : null,
        model: useUserGemini
            ? (aiModel.trim().isEmpty ? 'gemini-2.5-flash' : aiModel.trim())
            : null,
      );
    } on ApiException catch (e) {
      throw StateError(e.message);
    }
  }

  Future<void> login(String handle, String password) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final data = await _api.login(handle.trim(), password);
      await _acceptSession(data);
      await _finishPendingInvite();
    } catch (e) {
      error = _friendlyError(e);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> register({
    required String handle,
    required String password,
    String? displayName,
  }) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final data = await _api.register(
        handle: handle.trim(),
        password: password,
        displayName: displayName,
      );
      await _acceptSession(data);
      await _finishPendingInvite();
    } catch (e) {
      error = _friendlyError(e);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> quickJoin({String? inviteHandle}) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final invite = (inviteHandle ?? pendingInviteHandle)?.trim();
      final data = await _api.quickJoin(inviteHandle: invite);
      final conversationId = data['conversationId'] as String?;
      if (conversationId != null && conversationId.isNotEmpty) {
        _pendingOpenConversationId = conversationId;
      }
      await _acceptSession(data);
      final creds = data['credentials'] as Map<String, dynamic>?;
      if (creds != null) {
        welcomeCredentials = {
          'handle': creds['handle'] as String,
          'password': creds['password'] as String,
        };
      }
      clearPendingInvite();
    } catch (e) {
      error = _friendlyError(e);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void clearWelcomeCredentials() {
    welcomeCredentials = null;
    notifyListeners();
  }

  void setError(String? message) {
    error = message;
    notifyListeners();
  }

  Future<void> _acceptSession(Map<String, dynamic> data) async {
    _api.token = data['token'] as String;
    user = PrivetUser.fromJson(data['user'] as Map<String, dynamic>);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('privet_token', _api.token!);
    await _rt.connect(_api.token!);
    await refreshInbox();
    final openId = _pendingOpenConversationId;
    _pendingOpenConversationId = null;
    if (openId != null) {
      await openConversation(openId);
    }
    unawaited(refreshAiStatus());
    unawaited(_onMobileSessionStarted());
    unawaited(refreshBlocked());
  }

  bool get _isMobilePlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _onMobileSessionStarted() async {
    await ensureNotificationPermission();
    // Android never re-shows the one-time notification dialog once dismissed —
    // without the permission, calls cannot ring. Detect the denied state so
    // the shell can point the user at Settings.
    if (_isMobilePlatform &&
        defaultTargetPlatform == TargetPlatform.android &&
        !(await mobileNotificationsEnabled())) {
      notificationsDenied = true;
      notifySession();
    }
    // Ask once so Android 14+ incoming calls can launch the full-screen
    // Accept/Decline screen (the native side no-ops when already granted).
    final prefs = await _prefs();
    if (!(prefs.getBool('privet_fsi_prompted') ?? false)) {
      await prefs.setBool('privet_fsi_prompted', true);
      unawaited(requestMobileFullScreenIntent());
    }
    // Foreground "Online" notification is intentionally not used — FCM
    // delivers messages/calls while backgrounded. Stop any leftover service
    // from older installs so the persistent shade entry disappears.
    unawaited(AndroidRealtimeService.stop());
    _attachAndroidCallChannel();
    await _attachMobilePushIfNeeded();
    await initMobilePush();
    // A share that cold-started the app is parsed natively before the engine
    // boots; stage it now that the session exists.
    unawaited(_pollSharedIntents());
    // If the native ring screen accepted or declined a call while the app was
    // killed (Flutter engine not running), replay that action now.
    unawaited(_replayPendingCallAction());
    // The killed-app FCM handler may have stashed an incoming call (full-screen
    // notification). Materialize it once the engine is up so the ring shows
    // even if the notification launch itself was not replayed.
    unawaited(_replayPendingIncomingCall());
  }

  /// Native Android ring screen pushes Accept/Decline over `privet/incoming_call`.
  void _attachAndroidCallChannel() {
    if (!_isMobilePlatform ||
        defaultTargetPlatform != TargetPlatform.android ||
        _androidCallChannelAttached) {
      return;
    }
    _androidCallChannelAttached = true;
    attachAndroidCallChannel(
      onAccept: (data) => unawaited(_acceptIncomingFromPush(data)),
      onDecline: (data) => unawaited(_declineIncomingFromPush(data)),
    );
  }

  void clearNotificationsDenied() {
    if (!notificationsDenied) return;
    notificationsDenied = false;
    notifySession();
  }

  Future<void> _attachMobilePushIfNeeded() async {
    if (_mobilePushAttached) return;
    _mobilePushAttached = true;
    await attachMobilePushHandlers(
      onOpenPayload: _handleMobilePushPayload,
      onAction: _handleMobilePushAction,
      onMessage: _handleMobilePushForeground,
    );
  }

  void _handleMobilePushAction(String actionId, Map<String, String> data) {
    if (actionId == 'answer') {
      unawaited(_acceptIncomingFromPush(data));
    } else if (actionId == 'decline') {
      unawaited(_declineIncomingFromPush(data));
    }
  }

  /// A call notification tap / full-screen launch / notification Answer button:
  /// rebuild the incoming ring from the push payload so Accept/Decline work
  /// even when the app was killed or the WS ring was missed.
  Future<void> _acceptIncomingFromPush(Map<String, String> data) async {
    await _materializeIncomingCallFromPush(data);
    final incoming = ringing;
    if (incoming == null) return;
    await acceptIncoming(withVideo: incoming.call.mode != 'audio');
  }

  Future<void> _declineIncomingFromPush(Map<String, String> data) async {
    await _materializeIncomingCallFromPush(data);
    if (ringing == null) return;
    rejectIncoming();
  }

  Future<void> _materializeIncomingCallFromPush(
    Map<String, String> data,
  ) async {
    final callId = data['callId'];
    final conversationId = data['conversationId'];
    if (callId == null || callId.isEmpty || conversationId == null) {
      return;
    }
    if (callSession != null || ringing != null) return;
    // Never revive a call whose ring window already closed (delayed FCM /
    // stale notification tap hours after the call).
    if (_isStaleIncomingCallPayload(data)) return;
    final me = user;
    if (me == null) return;
    final fromId = data['fromUserId'] ?? '';
    final mode = data['mode'] ?? 'video';

    unawaited(refreshInbox().catchError((_) {}));
    PrivetUser? peer;
    for (final u in directory) {
      if (u.id == fromId) {
        peer = u;
        break;
      }
    }
    peer ??= PrivetUser(
      id: fromId,
      handle: data['callerHandle'] ?? '',
      displayName: data['callerDisplayName'] ?? 'Peer',
      avatarHue: int.tryParse(data['callerAvatarHue'] ?? '') ?? 160,
    );

    ringing = ActiveCall(
      call: CallInfo(
        id: callId,
        conversationId: conversationId,
        mode: mode,
        fromUserId: fromId,
        toUserId: me.id,
      ),
      phase: CallPhase.incoming,
      peer: peer,
      isCaller: false,
      withVideo: mode != 'audio',
    );
    callMinimized = false;
    startIncomingCallSound();
    // CallOverlay renders off callTick — without this the full-screen
    // Accept/Decline view never appears on incoming calls.
    notifyCall();
  }

  /// True when a push/notification payload is older than the server ring window.
  bool _isStaleIncomingCallPayload(Map<String, String> data) {
    final createdAt = int.tryParse(data['createdAt'] ?? '') ?? 0;
    if (createdAt <= 0) return false;
    return DateTime.now().millisecondsSinceEpoch - createdAt > 90_000;
  }

  Future<void> _clearPendingIncomingCallStash() async {
    try {
      final prefs = await _prefs();
      await prefs.remove('pending_incoming_call');
      await prefs.remove('pending_incoming_call_at');
    } catch (_) {}
  }

  /// On a cold start, check whether the native ring screen stored a pending
  /// accept/decline while the Flutter engine was not yet running. If so,
  /// materialize the call and replay the action.
  Future<void> _replayPendingCallAction() async {
    if (!_isMobilePlatform || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final pending = await readPendingCallAction();
    if (pending == null) return;
    await clearPendingCallAction();

    final action = pending['action'] ?? '';
    if (action != 'accept' && action != 'decline') return;

    final callId = pending['callId'] ?? '';
    if (callId.isEmpty) return;

    // The call metadata is carried in the pending action payload, so we can
    // reconstruct the incoming ring even if the original FCM push has already
    // been consumed by getInitialMessage (which fires only once).
    final fromId = pending['fromUserId'] ?? '';
    final mode = pending['mode'] ?? 'audio';
    final conversationId = pending['conversationId'] ?? '';
    final me = user;
    if (me == null) return;

    // Already ringing or in a call — the pending action is stale.
    if (callSession != null || ringing != null) return;

    // Resolve the caller from the directory (may have populated during
    // login/startup). Fall back to the push payload fields.
    PrivetUser? peer;
    for (final u in directory) {
      if (u.id == fromId) {
        peer = u;
        break;
      }
    }
    peer ??= PrivetUser(
      id: fromId,
      handle: pending['callerHandle'] ?? '',
      displayName: pending['callerDisplayName'] ?? 'Peer',
      avatarHue: int.tryParse(pending['callerAvatarHue'] ?? '') ?? 160,
    );

    ringing = ActiveCall(
      call: CallInfo(
        id: callId,
        conversationId: conversationId,
        mode: mode,
        fromUserId: fromId,
        toUserId: me.id,
      ),
      phase: CallPhase.incoming,
      peer: peer,
      isCaller: false,
      withVideo: mode != 'audio',
    );
    callMinimized = false;
    notifyCall();
    startIncomingCallSound();

    if (action == 'accept') {
      await acceptIncoming(withVideo: mode != 'audio');
    } else {
      rejectIncoming();
    }
  }

  /// Post the native Teams-style ring for a ringing [call] from [from].
  /// Marks the call in SharedPreferences so the FCM background handler knows
  /// not to stack a second (Flutter-built) full-screen notification.
  Future<void> _showAndroidIncomingRing(CallInfo call, PrivetUser from) async {
    await showAndroidIncomingCall({
      'callId': call.id,
      'conversationId': call.conversationId,
      'mode': call.mode,
      'fromUserId': from.id,
      'callerDisplayName': from.displayName,
      'callerHandle': from.handle,
      'callerAvatarHue': '${from.avatarHue}',
    });
    try {
      final prefs = await _prefs();
      await prefs.setBool('native_call_handled_${call.id}', true);
    } catch (_) {}
  }

  /// Cold start: the killed-app FCM background handler stashed an incoming
  /// call under `pending_incoming_call` and posted a full-screen notification
  /// that launches the app. Materialize the ring even if the
  /// notification-response replay was missed.
  Future<void> _replayPendingIncomingCall() async {
    if (!_isMobilePlatform || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final prefs = await _prefs();
    final raw = prefs.getString('pending_incoming_call');
    if (raw == null || raw.isEmpty) return;
    final stashedAt = prefs.getInt('pending_incoming_call_at') ?? 0;
    await prefs.remove('pending_incoming_call');
    await prefs.remove('pending_incoming_call_at');
    // The server-side ring timeout is 60s — never ring for a stale call.
    // [stashedAt] is the call's createdAt when known (see background handler).
    if (DateTime.now().millisecondsSinceEpoch - stashedAt > 90_000) return;
    if (callSession != null || ringing != null) return;
    final data = decodeNotificationPayload(raw);
    if (_isStaleIncomingCallPayload(data)) return;
    await _materializeIncomingCallFromPush(data);
  }

  /// Dismiss the native ring for [callId] and forget its dedup marker.
  Future<void> _cancelAndroidIncoming(String callId) async {
    if (callId.isEmpty) return;
    await cancelAndroidIncomingCall(callId);
    try {
      final prefs = await _prefs();
      await prefs.remove('native_call_handled_$callId');
    } catch (_) {}
  }

  /// The app left the foreground while an incoming call was ringing: hand the
  /// ring over to the native full-screen screen (lock / switch apps still
  /// shows the call, Teams-style).
  Future<void> postAndroidRingWhenBackgrounded() async {
    if (!_isMobilePlatform || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final ring = ringing;
    if (ring == null || ring.isCaller) return;
    stopIncomingCallSound();
    await _showAndroidIncomingRing(ring.call, ring.peer);
  }

  /// Returning to the foreground hands the ring back to the in-app overlay.
  Future<void> cancelAndroidRingOnForeground() async {
    if (!_isMobilePlatform || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final ring = ringing;
    if (ring == null) return;
    await _cancelAndroidIncoming(ring.call.id);
    startIncomingCallSound();
  }

  void _handleMobilePushPayload(Map<String, String> data) {
    final type = data['type'] ?? '';
    // Silent cancel from another device — never steal focus.
    if (type == 'call.cancel' || type == 'call.ended') {
      unawaited(_handleCallEnded(data['callId']));
      return;
    }
    // Notification taps often deliver the payload while another app still
    // owns the screen — force MainActivity forward first.
    unawaited(bringMobileAppToFront());
    if (type == 'call.incoming') {
      unawaited(_materializeIncomingCallFromPush(data));
      return;
    }
    final chatId = data['conversationId'];
    if (chatId != null && chatId.isNotEmpty) {
      unawaited(
        _openConversationFromNotification(chatId, messageId: data['messageId']),
      );
    }
  }

  /// Foreground FCM for a normal message. The server pushes FCM for every
  /// message even when a socket is registered, so the push is the only reliable
  /// signal when the WS went half-open (the classic "notification arrived, but
  /// the message is not in the chat" case). Verify against the local cache and
  /// pull over HTTP when the socket missed it.
  void _handleMobilePushForeground(Map<String, String> data) {
    if (!mobileAppInForeground) return;
    final chatId = data['conversationId'];
    final messageId = data['messageId'];
    if (chatId == null || chatId.isEmpty) return;
    final cached = messagesByChat[chatId];
    final deliveredBySocket =
        messageId != null &&
        messageId.isNotEmpty &&
        (cached?.any((m) => m.id == messageId) ?? false);
    // Healthy socket: it already applied the message, nothing to repair.
    if (deliveredBySocket) return;
    if (cached != null && historyLoaded.contains(chatId)) {
      unawaited(_resyncHistory(chatId).catchError((_) {}));
    }
    // Coalesced HTTP inbox pull so badges/previews do not stay stale either.
    _scheduleInboxReconcile();
  }

  /// FCM / local-notification tap: the WS gap while backgrounded never
  /// delivered this message, and inbox [lastMessage] is still stale, so
  /// [openConversation] would no-op on an already-loaded cache.
  Future<void> _openConversationFromNotification(
    String chatId, {
    String? messageId,
  }) async {
    await openConversation(chatId, forceResync: true);
    if (messageId != null && messageId.isNotEmpty) {
      unawaited(() async {
        try {
          await ensureMessageLoaded(chatId, messageId);
        } catch (_) {}
      }());
    }
    unawaited(refreshInbox().catchError((_) {}));
  }

  String _friendlyError(Object e) {
    if (e is ApiException) return e.message;
    final text = e.toString();
    if (text.contains('SocketException') ||
        text.contains('Connection reset') ||
        text.contains('Connection closed') ||
        text.contains('Broken pipe')) {
      return 'Could not reach the server — try again';
    }
    if (e is FileTooLargeException) return e.toString();
    if (text.contains('Unexpected character') ||
        text.contains('FormatException')) {
      return 'Upload failed — the server rejected the file';
    }
    return text;
  }

  Future<void> logout() async {
    await endCall(local: true);
    if (_fcmToken != null) {
      unawaited(_api.unregisterDeviceToken(_fcmToken!).catchError((_) {}));
      _fcmToken = null;
    }
    await AndroidRealtimeService.stop();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('privet_token');
    await _rt.disconnect();
    _api.token = null;
    user = null;
    conversations = [];
    messagesByChat.clear();
    historyLoaded.clear();
    _historyLoading.clear();
    hasMoreByChat.clear();
    loadingOlder.clear();
    _pendingWsMessages.clear();
    tasksByChat.clear();
    taskHistoryByChat.clear();
    taskHistoryHasMoreByChat.clear();
    taskHistoryLoadingOlder.clear();
    remindersByChat.clear();
    reminderHistoryByChat.clear();
    online.clear();
    lastSeen.clear();
    blocked = [];
    autoAllowControlUserIds.clear();
    activeConversationId = null;
    ringing = null;
    notifyListeners();
  }

  Future<void> refreshInbox() async {
    conversations = await _api.conversations();
    try {
      directory = await _api.users();
    } catch (_) {
      // Keep the previous directory: a failing /users must not skip the
      // notifyInbox()/stale-history merge below, which is what recovers the
      // messages that landed while the app was backgrounded.
    }
    notifyInbox();
    warmRecentMedia();
    // Reconnect/resume refresh the inbox preview over HTTP, but WS message
    // events from the disconnect window are gone. Merge any chat whose
    // lastMessage is missing from the local history cache.
    unawaited(_resyncStaleHistories().catchError((_) {}));
  }

  /// Coalesce structural inbox refreshes so rapid messages don't hammer HTTP.
  void _scheduleInboxReconcile() {
    _inboxReconcileTimer?.cancel();
    _inboxReconcileTimer = Timer(const Duration(seconds: 3), () {
      unawaited(refreshInbox().catchError((_) {}));
    });
  }

  bool _warmPassPending = false;
  bool _warmPassRunning = false;
  final Set<String> _mediaWarming = {};

  /// Best-effort background pre-warm: downloads the newest unique image
  /// attachments into the on-device media cache so the last ~20 media open
  /// instantly even on a cold start. Idempotent — already-cached URLs resolve
  /// from disk/IndexedDB with no network round-trip, and bursts from chat
  /// scrolling / WS delivery collapse into a single pass.
  void warmRecentMedia() {
    _warmPassPending = true;
    Future.microtask(() {
      if (!_warmPassPending) return;
      _warmPassPending = false;
      unawaited(_runMediaWarmPass());
    });
  }

  Future<void> _runMediaWarmPass() async {
    if (_warmPassRunning) return;
    _warmPassRunning = true;
    try {
      final seen = <String>{};
      final queue = <String>[];

      void collect(ChatMessage message) {
        for (final attachment in message.mediaItems) {
          if (attachment.kind != 'image') continue;
          final url = _api.absoluteMediaUrl(attachment.mediaUrl);
          if (url.isEmpty || !seen.add(url)) continue;
          queue.add(url);
        }
      }

      // Newest first: the conversation list is already ordered by recency and
      // each chat's messages are ascending, so walk them backwards.
      for (final c in conversations) {
        final last = c.lastMessage;
        if (last == null) continue;
        collect(last);
        if (queue.length >= kMediaCacheMaxEntries) break;
      }
      if (queue.length < kMediaCacheMaxEntries) {
        // The open chat first — its media is what's on screen right now, so
        // warm it before everything else.
        final activeId = activeConversationId;
        final activeList = activeId != null ? messagesByChat[activeId] : null;
        final lists = <List<ChatMessage>>[
          ?activeList,
          for (final e in messagesByChat.entries)
            if (e.key != activeId) e.value,
        ];
        outer:
        for (final list in lists) {
          for (var i = list.length - 1; i >= 0; i--) {
            collect(list[i]);
            if (queue.length >= kMediaCacheMaxEntries) break outer;
          }
        }
      }
      if (queue.isEmpty) return;

      // Pin the queue so downloads during this pass never evict another
      // still-current entry — the same pass would then re-download it, and the
      // cache would churn on every boot instead of reaching a stable set.
      mediaCachePin(queue);

      var index = 0;
      Future<void> worker() async {
        while (true) {
          final i = index++;
          if (i >= queue.length) return;
          final url = queue[i];
          if (!_mediaWarming.add(url)) continue;
          try {
            await prefetchImageForCopy(url);
          } catch (_) {
            // Best-effort warming — a failed URL must not break the pass.
          } finally {
            _mediaWarming.remove(url);
          }
        }
      }

      await Future.wait([worker(), worker(), worker()]);
    } catch (_) {
      // Cache warming is best-effort; never let it break the app.
    } finally {
      mediaCacheUnpin();
      _warmPassRunning = false;
      if (_warmPassPending) {
        _warmPassPending = false;
        unawaited(_runMediaWarmPass());
      }
    }
  }

  String _sqlTimestamp(DateTime dt) =>
      dt.toUtc().toIso8601String().replaceFirst('T', ' ').split('.').first;

  List<ChatMessage> _mergeMessages(
    List<ChatMessage> base,
    List<ChatMessage> extra,
  ) {
    final byId = <String, ChatMessage>{};
    for (final m in base) {
      byId[m.id] = m;
    }
    for (final m in extra) {
      byId[m.id] = m;
    }
    final merged = byId.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return merged;
  }

  bool _historyMissingLastMessage(String id, ChatMessage? last) {
    if (last == null) return false;
    final list = messagesByChat[id];
    if (list == null || list.isEmpty) return true;
    return !list.any((m) => m.id == last.id);
  }

  /// Force-fetch recent messages even when [historyLoaded] already contains
  /// [id]. Used after reconnect when the inbox preview is ahead of the pane.
  Future<void> _resyncHistory(String id) async {
    if (_historyLoading.contains(id)) {
      _historyResyncQueued.add(id);
      return;
    }
    _historyLoading.add(id);
    try {
      final remote = await _api
          .messages(id, limit: messagePageSize)
          .timeout(_syncTimeout);
      final existing = messagesByChat[id] ?? const <ChatMessage>[];
      messagesByChat[id] = _mergeMessages(remote, existing);
      hasMoreByChat[id] = remote.length >= messagePageSize;
      historyLoaded.add(id);
      _applyPendingMessages(id);
      notifyChat();
      warmRecentMedia();
    } catch (_) {
      // Keep the existing cache; the next reconnect/open can retry.
    } finally {
      _historyLoading.remove(id);
      if (_historyResyncQueued.remove(id)) {
        unawaited(_resyncHistory(id));
      }
    }
  }

  Future<void> _resyncStaleHistories() async {
    final stale = <String>[];
    for (final c in conversations) {
      if (!historyLoaded.contains(c.id)) continue;
      if (_historyMissingLastMessage(c.id, c.lastMessage)) {
        stale.add(c.id);
      }
    }
    // Prefer the open chat so the pane catches up before background ones.
    final active = activeConversationId;
    if (active != null && stale.contains(active)) {
      stale.remove(active);
      stale.insert(0, active);
    }
    for (final id in stale) {
      await _resyncHistory(id);
    }
  }

  void _applyPendingMessages(String id) {
    final pending = _pendingWsMessages.remove(id);
    if (pending == null || pending.isEmpty) return;
    var list = List<ChatMessage>.from(messagesByChat[id] ?? const []);
    for (final message in pending) {
      if (!list.any((m) => m.id == message.id)) {
        list.add(message);
      }
    }
    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    messagesByChat[id] = list;
  }

  Future<void> ensureHistory(String id) async {
    if (historyLoaded.contains(id) || _historyLoading.contains(id)) return;
    _historyLoading.add(id);
    // #region agent log
    final sw = Stopwatch()..start();
    // #endregion
    try {
      final remote = await _api
          .messages(id, limit: messagePageSize)
          .timeout(_syncTimeout);
      final existing = messagesByChat[id] ?? const <ChatMessage>[];
      messagesByChat[id] = _mergeMessages(remote, existing);
      hasMoreByChat[id] = remote.length >= messagePageSize;
      historyLoaded.add(id);
      _applyPendingMessages(id);
      notifyListeners();
      warmRecentMedia();
      // #region agent log
      agentDebugLog(
        hypothesisId: 'H6',
        location: 'state.dart:ensureHistory',
        message: 'history loaded',
        data: {
          'id': id,
          'elapsedMs': sw.elapsedMilliseconds,
          'count': messagesByChat[id]?.length ?? 0,
        },
      );
      // #endregion
    } catch (e) {
      // Keep key absent so a later open/WS retry can load history.
      if (!historyLoaded.contains(id)) {
        messagesByChat.remove(id);
      }
      rethrow;
    } finally {
      _historyLoading.remove(id);
      if (_historyResyncQueued.remove(id)) {
        unawaited(_resyncHistory(id));
      }
    }
  }

  Future<bool> loadOlderMessages(String id) async {
    if (!historyLoaded.contains(id)) return false;
    if (hasMoreByChat[id] == false) return false;
    if (loadingOlder.contains(id)) return false;
    final list = messagesByChat[id];
    if (list == null || list.isEmpty) {
      hasMoreByChat[id] = false;
      notifyListeners();
      return false;
    }
    loadingOlder.add(id);
    notifyListeners();
    try {
      final oldest = list.first;
      final older = await _api
          .messages(
            id,
            limit: messagePageSize,
            before: _sqlTimestamp(oldest.createdAt),
          )
          .timeout(_syncTimeout);
      if (older.isEmpty) {
        hasMoreByChat[id] = false;
        return false;
      }
      messagesByChat[id] = _mergeMessages(older, list);
      hasMoreByChat[id] = older.length >= messagePageSize;
      return true;
    } finally {
      loadingOlder.remove(id);
      notifyListeners();
    }
  }

  /// Ensure [messageId] is present in the local cache, loading older pages as
  /// needed. Waits out in-flight page loads (they used to make a search jump
  /// bail out silently) and keeps paging until the message is found or history
  /// is exhausted.
  Future<bool> ensureMessageLoaded(String chatId, String messageId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (true) {
      final list = messagesByChat[chatId];
      if (list != null && list.any((m) => m.id == messageId)) return true;
      if (historyLoaded.contains(chatId) && hasMoreByChat[chatId] == false) {
        return false;
      }
      if (DateTime.now().isAfter(deadline)) return false;

      if (_historyLoading.contains(chatId) || loadingOlder.contains(chatId)) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        continue;
      }
      if (!historyLoaded.contains(chatId)) {
        try {
          await ensureHistory(chatId);
        } catch (_) {
          return false;
        }
        continue;
      }
      try {
        final loaded = await loadOlderMessages(chatId);
        if (!loaded) {
          if (hasMoreByChat[chatId] == false) {
            final cur = messagesByChat[chatId] ?? const <ChatMessage>[];
            return cur.any((m) => m.id == messageId);
          }
          // A page was likely in flight; wait a beat and re-check.
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      } catch (_) {
        return false;
      }
    }
  }

  Future<List<ChatMessage>> searchInConversation(
    String conversationId,
    String query,
  ) => _api.searchInConversation(conversationId, query);

  /// Tapping the already-active conversation in the sidebar — closes any open
  /// pane overlays (tasks / payments / reminders / shared media) and returns to
  /// the chat. Mirrors the effect of the pane's X button.
  void reopenActiveConversation() {
    if (activeConversationId == null) return;
    reopenChatTick.value++;
  }

  Future<void> openConversation(String id, {bool forceResync = false}) async {
    // Opening a chat is intentional presence so attachChatSurface can mark-read.
    _lastUserPresence = DateTime.now();
    unlockNotificationAudio();
    // #region agent log
    final sw = Stopwatch()..start();
    agentDebugLog(
      hypothesisId: 'H6',
      location: 'state.dart:openConversation',
      message: 'openConversation begin',
      data: {'id': id},
    );
    // #endregion
    activeConversationId = id;
    typingUserId = typingByChat[id];
    final idx = conversations.indexWhere((c) => c.id == id);
    if (idx >= 0) {
      final lr = conversations[idx].lastReadAt;
      _aiUnreadSince[id] = lr == null
          ? null
          : lr
                .toUtc()
                .toIso8601String()
                .replaceFirst('T', ' ')
                .split('.')
                .first;
    }
    try {
      // After long idle, inbox preview can be ahead of a still-"loaded"
      // history cache; force-merge when lastMessage is missing locally.
      // Notification taps pass [forceResync] because inbox lastMessage is
      // still the pre-background snapshot at this moment.
      final last = idx >= 0 ? conversations[idx].lastMessage : null;
      if (forceResync ||
          (historyLoaded.contains(id) &&
              _historyMissingLastMessage(id, last))) {
        await _resyncHistory(id);
      }
      if (!historyLoaded.contains(id)) {
        await ensureHistory(id);
      }
    } catch (e) {
      error = _friendlyError(e);
    }
    if (!tasksByChat.containsKey(id)) {
      try {
        tasksByChat[id] = await _api.tasks(id);
      } catch (_) {
        tasksByChat[id] = [];
      }
    }
    if (!remindersByChat.containsKey(id)) {
      try {
        remindersByChat[id] = await _api.reminders(id);
      } catch (_) {
        remindersByChat[id] = [];
      }
    }
    if (!reminderHistoryByChat.containsKey(id)) {
      await refreshReminderHistory(id);
    }
    if (!taskHistoryByChat.containsKey(id)) {
      await refreshTaskHistory(id);
    }
    // Clear unread locally only when this window is actually focused —
    // otherwise an open chat in the background would swallow badges.
    if (idx >= 0 &&
        conversations[idx].unreadCount > 0 &&
        !documentHidden &&
        documentHasFocus) {
      conversations[idx] = conversations[idx].copyWith(unreadCount: 0);
    }
    notifyShell();
    notifyChatAndInbox();
    // Mark read only when this window is focused and recently used.
    if (_canMarkReadNow) {
      _markRead(id, reason: 'openConversation');
    }
    // #region agent log
    agentDebugLog(
      hypothesisId: 'H6',
      location: 'state.dart:openConversation',
      message: 'openConversation end',
      data: {
        'id': id,
        'elapsedMs': sw.elapsedMilliseconds,
        'msgCount': messagesByChat[id]?.length ?? 0,
      },
    );
    // #endregion
  }

  void attachChatSurface(String conversationId) {
    _surfaceChatId = conversationId;
    if (conversationId == activeConversationId && _canMarkReadNow) {
      final idx = conversations.indexWhere((c) => c.id == conversationId);
      if (idx >= 0 && conversations[idx].unreadCount > 0) {
        conversations[idx] = conversations[idx].copyWith(unreadCount: 0);
        notifyListeners();
      }
      _markRead(conversationId, reason: 'attachChatSurface');
    }
  }

  void detachChatSurface(String conversationId) {
    if (_surfaceChatId == conversationId) {
      _surfaceChatId = null;
    }
  }

  /// Route the pending share into [conversationId] and stage it in that
  /// chat's composer (files attached, shared text pre-filled) for review.
  /// The pending share is cleared first so the "Send to…" picker cannot
  /// re-open mid-route.
  Future<void> routeSharedDraftTo(String conversationId) async {
    final share = pendingShare;
    if (share == null) return;
    pendingShare = null;
    notifySession();
    await openConversation(conversationId);
    if (share.isEmpty) return;
    // ConversationPane mounts (and registers its composer hooks) in the frame
    // after openConversation's notifyShell — hand off after that frame.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final file in share.files) {
        attachMediaToComposer(file);
      }
      final text = share.text;
      if (text != null && text.trim().isNotEmpty) {
        attachTextToComposer(text, subject: share.subject);
      }
    });
  }

  /// User dismissed the "Send to…" picker without choosing a chat.
  void discardPendingShare() {
    if (pendingShare == null) return;
    pendingShare = null;
    notifySession();
  }

  /// Call from UI pointer/keyboard activity so idle windows don't eat unread.
  ///
  /// When the user returns to an open chat that accumulated unread while AFK,
  /// clear the badge and sync the read cursor immediately (debounced) — otherwise
  /// the count sticks until the next message / tab-focus event.
  void noteUserPresence() {
    _lastUserPresence = DateTime.now();
    unlockNotificationAudio();
    _clearUnreadIfViewingPresent();
  }

  bool get _userRecentlyPresent =>
      DateTime.now().difference(_lastUserPresence) <
      const Duration(seconds: 45);

  bool get _canMarkReadNow =>
      chatSurfaceMounted &&
      !documentHidden &&
      documentHasFocus &&
      _userRecentlyPresent;

  /// Drop the inbox badge for the open chat once the user is present again.
  void _clearUnreadIfViewingPresent() {
    final id = activeConversationId;
    if (id == null || !_canMarkReadNow) return;
    final idx = conversations.indexWhere((c) => c.id == id);
    if (idx < 0 || conversations[idx].unreadCount <= 0) return;
    conversations[idx] = conversations[idx].copyWith(unreadCount: 0);
    notifyInbox();
    _scheduleFocusedRead();
  }

  void _scheduleFocusedRead() {
    _focusedReadTimer?.cancel();
    _focusedReadTimer = Timer(const Duration(milliseconds: 400), () {
      final id = activeConversationId;
      if (id == null || !_canMarkReadNow) return;
      _markRead(id, reason: 'focusedRead');
    });
  }

  void _markRead(String conversationId, {String reason = ''}) {
    final list = messagesByChat[conversationId];
    final lastId = list != null && list.isNotEmpty ? list.last.id : null;
    final focused = _canMarkReadNow;
    _rt.markRead(
      conversationId: conversationId,
      messageId: lastId,
      focused: focused,
    );
    // Fire-and-forget HTTP too (survives if WS flaky).
    _api
        .markRead(conversationId, messageId: lastId, focused: focused)
        .catchError((_) => <String, dynamic>{});
  }

  Future<void> setMuted(String conversationId, {required bool muted}) async {
    await _api.setMuted(conversationId, muted: muted);
    final idx = conversations.indexWhere((c) => c.id == conversationId);
    if (idx >= 0) {
      conversations[idx] = conversations[idx].copyWith(muted: muted);
      notifyListeners();
    } else {
      await refreshInbox();
    }
  }

  Future<void> setPinned(String conversationId, {required bool pinned}) async {
    await _api.setPinned(conversationId, pinned: pinned);
    await refreshInbox();
  }

  Future<void> refreshBlocked() async {
    try {
      blocked = await _api.blockedUsers();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> blockUser(String userId) async {
    blocked = await _api.blockUser(userId);
    // Drop open DM with blocked peer from local inbox view.
    conversations.removeWhere((c) => !c.isGroup && c.peer?.id == userId);
    if (activeConversationId != null &&
        !conversations.any((c) => c.id == activeConversationId)) {
      activeConversationId = null;
    }
    directory.removeWhere((u) => u.id == userId);
    notifyListeners();
    await refreshInbox();
  }

  Future<void> unblockUser(String userId) async {
    blocked = await _api.unblockUser(userId);
    notifyListeners();
    await refreshInbox();
  }

  Future<void> updateProfile({
    String? displayName,
    String? avatarUrl,
    int? avatarHue,
    bool clearAvatar = false,
  }) async {
    user = await _api.updateProfile(
      displayName: displayName,
      avatarUrl: avatarUrl,
      avatarHue: avatarHue,
      clearAvatar: clearAvatar,
    );
    notifyListeners();
  }

  Future<void> forwardMessage({
    required String messageId,
    required String toConversationId,
  }) async {
    final result = await _api.forwardMessage(
      conversationId: toConversationId,
      messageId: messageId,
    );
    final message = result.message;
    final list = List<ChatMessage>.from(messagesByChat[toConversationId] ?? []);
    if (!list.any((m) => m.id == message.id)) {
      list.add(message);
      messagesByChat[toConversationId] = list;
    }
    final source = result.sourceMessage;
    if (source != null) {
      _replaceMessage(source);
    }
    notifyListeners();
    await refreshInbox();
  }

  DateTime? lastSeenFor(String? userId) {
    if (userId == null) return null;
    return lastSeen[userId];
  }

  String presenceLabel(String? userId) {
    if (userId == null) return '';
    if (online.contains(userId)) return 'online';
    final at = lastSeen[userId];
    if (at == null) return 'offline';
    return 'last seen ${_formatLastSeen(at)}';
  }

  /// Best-effort display name for a peer (DM peer, directory, recent messages).
  String displayNameFor(String? userId) {
    if (userId == null) return 'Someone';
    for (final c in conversations) {
      final peer = c.peer;
      if (peer?.id == userId && peer!.displayName.trim().isNotEmpty) {
        return peer.displayName.trim();
      }
    }
    for (final u in directory) {
      if (u.id == userId && u.displayName.trim().isNotEmpty) {
        return u.displayName.trim();
      }
    }
    for (final list in messagesByChat.values) {
      for (var i = list.length - 1; i >= 0; i--) {
        final s = list[i].sender;
        if (s.id == userId && s.displayName.trim().isNotEmpty) {
          return s.displayName.trim();
        }
      }
    }
    return 'Someone';
  }

  /// Header / bubble label: `"typing…"` in DMs, `"Alex is typing…"` in groups.
  String typingLabel({String? conversationId, bool includeName = false}) {
    final chatId = conversationId ?? activeConversationId;
    if (chatId == null) return 'typing…';
    final typerId = typingByChat[chatId];
    if (typerId == null) return 'typing…';
    if (!includeName) {
      final idx = conversations.indexWhere((c) => c.id == chatId);
      if (idx >= 0 && conversations[idx].isGroup) {
        includeName = true;
      }
    }
    if (!includeName) return 'typing…';
    return '${displayNameFor(typerId)} is typing…';
  }

  bool isTypingIn(String conversationId) =>
      typingByChat.containsKey(conversationId);

  static String _peerMessageKey(String conversationId, String userId) =>
      '$conversationId:$userId';

  void _setPeerTyping(String conversationId, String typerId) {
    // A trailing typing pulse can arrive after their message on the wire.
    // Ignore briefly so the dots do not reappear after the bubble.
    final lastMsg =
        _lastPeerMessageAt[_peerMessageKey(conversationId, typerId)];
    if (lastMsg != null &&
        DateTime.now().difference(lastMsg) <
            const Duration(milliseconds: 2000)) {
      return;
    }
    typingByChat[conversationId] = typerId;
    if (conversationId == activeConversationId) {
      typingUserId = typerId;
    }
    _typingClearTimers.remove(conversationId)?.cancel();
    // Client emits every ~800ms while composing; TTL covers a few missed
    // pulses without leaving the indicator stuck after they stop.
    _typingClearTimers[conversationId] = Timer(
      const Duration(milliseconds: 2800),
      () {
        if (typingByChat[conversationId] != typerId) return;
        typingByChat.remove(conversationId);
        if (typingUserId == typerId && activeConversationId == conversationId) {
          typingUserId = null;
        }
        notifyTypingOnly();
        notifyInbox();
      },
    );
    notifyTypingOnly();
    notifyInbox();
  }

  void _clearPeerTyping(String conversationId, {String? onlyUserId}) {
    final current = typingByChat[conversationId];
    if (current == null) return;
    if (onlyUserId != null && current != onlyUserId) return;
    typingByChat.remove(conversationId);
    _typingClearTimers.remove(conversationId)?.cancel();
    if (activeConversationId == conversationId) {
      typingUserId = null;
    }
    notifyTypingOnly();
    notifyInbox();
  }

  /// Drop any pending trailing typing pulse so send cannot re-announce typing.
  void stopOutgoingTyping() {
    _typingThrottle.cancel();
  }

  static String _formatLastSeen(DateTime at) {
    final local = at.toLocal();
    final now = DateTime.now();
    final diff = now.difference(local);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24 && now.day == local.day) {
      final h = local.hour.toString().padLeft(2, '0');
      final m = local.minute.toString().padLeft(2, '0');
      return 'today $h:$m';
    }
    if (diff.inDays < 7) {
      const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
      return days[local.weekday - 1];
    }
    return '${local.day}/${local.month}/${local.year}';
  }

  Future<void> initMobilePush() async {
    if (kIsWeb) return;
    try {
      final token = await registerMobilePushToken();
      if (token == null || token.isEmpty) return;
      _fcmToken = token;
      final platform = defaultTargetPlatform == TargetPlatform.iOS
          ? 'ios'
          : 'android';
      await _api.registerDeviceToken(token: token, platform: platform);
    } catch (e, st) {
      debugPrint('[privet] initMobilePush failed: $e\n$st');
    }
  }

  Future<void> editMessage(String messageId, String body) async {
    final text = expandEmoticons(body.trim());
    if (text.isEmpty) return;
    _rt.editMessage(
      messageId: messageId,
      body: applyDefaultMessageFont(text, chatFontFamily),
    );
  }

  Future<void> deleteMessage(String messageId) async {
    _rt.deleteMessage(messageId: messageId);
  }

  Future<SearchResults> search(String query) => _api.search(query);

  Future<void> ensureNotificationPermission() async {
    if (notificationsGranted) return;
    await requestNotificationPermission();
  }

  void onAppPaused() {
    _pausedAt ??= DateTime.now();
  }

  /// Reconnect WS and refresh inbox when the app returns to foreground.
  Future<void> onAppResumed() async {
    final token = _api.token;
    if (user == null || token == null) return;
    _pausedAt = null;
    final inCall = callSession != null || ringing != null;
    // Phones freeze the isolate while backgrounded: the socket becomes a
    // half-open corpse (no FIN, pingInterval never ran) while FCM keeps
    // delivering notifications, and even a few hundred ms of background is
    // enough to poison it. There is no reliable "still alive" signal, so always
    // reopen on resume outside a call. RealtimeClient coalesces back-to-back
    // resumes and leaves a socket younger than two seconds alone.
    final forceSocket = _isMobilePlatform && !inCall;
    // Kick the socket open in the background: the HTTP resync below must never
    // wait for a handshake that a flaky network can stall.
    unawaited(() async {
      try {
        await _rt.ensureConnected(token, force: forceSocket);
      } catch (e) {
        // A dead network or an already-closed sink must never break the resume;
        // the HTTP resync below is what makes missed messages appear.
        debugPrint('[privet] resume reconnect failed: $e');
      }
    }());
    unawaited(_resyncAfterReconnect(forceActiveHistory: _isMobilePlatform));
    // Notification tap often lands on the already-open chat whose cache
    // missed the FCM-only message. Don't wait for inbox lastMessage.
    if (_isMobilePlatform) {
      final id = activeConversationId;
      if (id != null) unawaited(_resyncHistory(id).catchError((_) {}));
    }
    // A share from another app brought us to the front — pick up the payload.
    unawaited(_pollSharedIntents());
  }

  /// Android only: read share-sheet payloads queued natively since the last
  /// poll and stage the first one for the "Send to…" picker. Extra queued
  /// payloads are dropped — users share one thing at a time.
  Future<void> _pollSharedIntents() async {
    if (!_isMobilePlatform || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      final drafts = await takePendingShares();
      if (drafts.isEmpty || pendingShare != null) return;
      pendingShare = drafts.first;
      notifySession();
    } catch (_) {
      // Channel not up yet (engine still warming) — the next resume or
      // session start re-polls, and the native side keeps the payload.
    }
  }

  static String _draftKey(String conversationId) =>
      'privet_draft_$conversationId';

  Future<String> loadDraft(String conversationId) async {
    final prefs = await _prefs();
    return prefs.getString(_draftKey(conversationId)) ?? '';
  }

  Future<void> saveDraft(String conversationId, String text) async {
    if (_lastDraftText == text) return;
    _lastDraftText = text;
    final prefs = await _prefs();
    final trimmed = text; // keep whitespace drafts
    if (trimmed.isEmpty) {
      await prefs.remove(_draftKey(conversationId));
    } else {
      await prefs.setString(_draftKey(conversationId), trimmed);
    }
  }

  Future<void> clearDraft(String conversationId) async {
    _lastDraftText = '';
    final prefs = await _prefs();
    await prefs.remove(_draftKey(conversationId));
  }

  List<TaskItem> tasksFor(String? conversationId) {
    if (conversationId == null) return const [];
    return tasksByChat[conversationId] ?? const [];
  }

  ConversationTasks taskBoardFor(String? conversationId) {
    final items = List<TaskItem>.from(tasksFor(conversationId));
    // Pinned always lead (header chip + list). Within each group, custom
    // order via sortOrder; new tasks get the next sort_order on create so
    // the default matches creation/date order. Subtasks keep parent grouping
    // via rootItems / subtasksOf.
    items.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final byOrder = a.sortOrder.compareTo(b.sortOrder);
      if (byOrder != 0) return byOrder;
      return a.createdAt.compareTo(b.createdAt);
    });
    return ConversationTasks(items: items);
  }

  List<TaskItem> taskHistoryFor(String? conversationId) {
    if (conversationId == null) return const [];
    return taskHistoryByChat[conversationId] ?? const [];
  }

  ConversationTasks taskHistoryBoardFor(String? conversationId) =>
      ConversationTasks(
        items: List<TaskItem>.from(taskHistoryFor(conversationId)),
      );

  bool taskHistoryHasMore(String? conversationId) =>
      conversationId != null &&
      (taskHistoryHasMoreByChat[conversationId] ?? false);

  Future<void> refreshTaskHistory(String conversationId) async {
    try {
      final page = await _api.taskHistory(
        conversationId,
        limit: taskHistoryPageSize,
      );
      taskHistoryByChat[conversationId] = page.items;
      taskHistoryHasMoreByChat[conversationId] = page.hasMore;
    } catch (_) {
      taskHistoryByChat[conversationId] = [];
      taskHistoryHasMoreByChat[conversationId] = false;
    }
    notifyListeners();
  }

  Future<bool> loadOlderTaskHistory(String conversationId) async {
    if (taskHistoryHasMoreByChat[conversationId] != true) return false;
    if (taskHistoryLoadingOlder.contains(conversationId)) return false;
    final existing = taskHistoryByChat[conversationId] ?? const [];
    final roots = existing.where((i) => !i.isSubtask).toList();
    if (roots.isEmpty) {
      taskHistoryHasMoreByChat[conversationId] = false;
      notifyListeners();
      return false;
    }
    final oldest = roots.last;
    final before = oldest.updatedAt ?? oldest.createdAt;
    taskHistoryLoadingOlder.add(conversationId);
    notifyListeners();
    try {
      final page = await _api.taskHistory(
        conversationId,
        limit: taskHistoryPageSize,
        before: _sqlTimestamp(before),
      );
      if (page.items.isEmpty) {
        taskHistoryHasMoreByChat[conversationId] = false;
        return false;
      }
      final seen = existing.map((e) => e.id).toSet();
      final merged = [
        ...existing,
        ...page.items.where((e) => !seen.contains(e.id)),
      ];
      taskHistoryByChat[conversationId] = merged;
      taskHistoryHasMoreByChat[conversationId] = page.hasMore;
      return true;
    } catch (_) {
      return false;
    } finally {
      taskHistoryLoadingOlder.remove(conversationId);
      notifyListeners();
    }
  }

  void _setTasks(String conversationId, List<TaskItem> items) {
    tasksByChat[conversationId] = items;
    notifyListeners();
  }

  Future<TaskItem> addTask({
    required String conversationId,
    required String body,
    String? messageId,
    String? mediaUrl,
    String? mimeType,
    String? fileName,
    List<MediaAttachment>? attachments,
    String? assignedTo,
    String? parentId,
    String status = 'todo',
    String priority = 'medium',
  }) async {
    final result = await _api.createTaskDetailed(
      conversationId: conversationId,
      body: body,
      messageId: messageId,
      mediaUrl: mediaUrl,
      mimeType: mimeType,
      fileName: fileName,
      attachments: attachments?.map((e) => e.toJson()).toList(),
      assignedTo: assignedTo,
      parentId: parentId,
      status: status,
      priority: priority,
    );
    _setTasks(conversationId, result.items);
    return result.item;
  }

  Future<void> addMessageToTask(ChatMessage message) async {
    final body = message.body.trim().isNotEmpty
        ? markupToPlain(message.body.trim())
        : switch (message.kind) {
            'image' => 'Photo',
            'video' => 'Video',
            'audio' => 'Audio',
            'voice' => 'Voice message',
            'file' => message.fileName ?? 'File',
            'album' => '${message.mediaItems.length} attachments',
            _ => 'Message',
          };
    final media = message.mediaItems.take(10).toList();
    await addTask(
      conversationId: message.conversationId,
      body: body,
      messageId: message.id,
      mediaUrl: media.isNotEmpty ? media.first.mediaUrl : null,
      mimeType: media.isNotEmpty ? media.first.mimeType : null,
      fileName: media.isNotEmpty ? media.first.fileName : null,
      attachments: media.isNotEmpty ? media : null,
    );
  }

  Future<void> setTaskStatus(TaskItem item, String status) async {
    final items = await _api.updateTask(taskId: item.id, status: status);
    _setTasks(item.conversationId, items);
    // History must be refreshed in both directions: marking done archives the
    // task, and restoring a done task brings it back to the open board.
    if (item.status == 'done' || status == 'done') {
      await refreshTaskHistory(item.conversationId);
    }
  }

  Future<void> setTaskPriority(TaskItem item, String priority) async {
    final items = await _api.updateTask(taskId: item.id, priority: priority);
    _setTasks(item.conversationId, items);
  }

  /// Persist a new sibling order after drag-and-drop. [orderedIds] must list
  /// every active root (or every subtask of [parentId]) in the desired order.
  Future<void> reorderTasks({
    required String conversationId,
    required List<String> orderedIds,
    String? parentId,
  }) async {
    if (orderedIds.length < 2) return;
    // Optimistic: rewrite local sortOrder so the list stays put while the
    // request is in flight (and so numbers update immediately).
    final current = List<TaskItem>.from(
      tasksByChat[conversationId] ?? const [],
    );
    if (current.isNotEmpty) {
      final orderIndex = <String, int>{
        for (var i = 0; i < orderedIds.length; i++) orderedIds[i]: i,
      };
      final next = current.map((t) {
        final idx = orderIndex[t.id];
        if (idx == null) return t;
        return t.copyWith(sortOrder: idx);
      }).toList();
      _setTasks(conversationId, next);
    }
    try {
      final items = await _api.reorderTasks(
        conversationId: conversationId,
        orderedIds: orderedIds,
        parentId: parentId,
      );
      _setTasks(conversationId, items);
    } catch (e) {
      // Reload so a failed reorder doesn't leave a stale optimistic order.
      try {
        final items = await _api.tasks(conversationId);
        _setTasks(conversationId, items);
      } catch (_) {}
      rethrow;
    }
  }

  /// Assign (or unassign, when [assigneeId] is null) a task to a member.
  Future<void> assignTask(TaskItem item, String? assigneeId) async {
    final items = await _api.updateTask(
      taskId: item.id,
      assignedTo: assigneeId ?? '',
    );
    _setTasks(item.conversationId, items);
  }

  Future<void> toggleTaskDone(TaskItem item) async {
    // Checkbox semantics: checked means "finished, awaiting confirmation" →
    // review. Unchecking returns the task to the open board (todo).
    await setTaskStatus(item, item.status == 'review' ? 'todo' : 'review');
  }

  Future<void> updateTaskBody(TaskItem item, String body) async {
    final items = await _api.updateTask(taskId: item.id, body: body);
    _setTasks(item.conversationId, items);
  }

  Future<void> attachTaskMedia({
    required TaskItem item,
    required String mediaUrl,
    String? mimeType,
    String? fileName,
  }) async {
    final next = [
      ...item.mediaItems,
      MediaAttachment(
        mediaUrl: mediaUrl,
        kind: looksLikeImage(mimeType: mimeType, filename: fileName)
            ? 'image'
            : 'file',
        mimeType: mimeType,
        fileName: fileName,
      ),
    ].take(10).toList();
    final items = await _api.updateTask(
      taskId: item.id,
      attachments: next.map((e) => e.toJson()).toList(),
    );
    _setTasks(item.conversationId, items);
  }

  Future<void> setTaskAttachments({
    required TaskItem item,
    required List<MediaAttachment> attachments,
  }) async {
    final items = await _api.updateTask(
      taskId: item.id,
      attachments: attachments.take(10).map((e) => e.toJson()).toList(),
    );
    _setTasks(item.conversationId, items);
  }

  Future<void> clearTaskMedia(TaskItem item) async {
    final items = await _api.updateTask(taskId: item.id, clearMedia: true);
    _setTasks(item.conversationId, items);
  }

  Future<void> removeTaskAttachment(TaskItem item, String mediaUrl) async {
    final next = item.mediaItems.where((m) => m.mediaUrl != mediaUrl).toList();
    if (next.isEmpty) {
      await clearTaskMedia(item);
      return;
    }
    await setTaskAttachments(item: item, attachments: next);
  }

  Future<void> deleteTask(TaskItem item) async {
    final items = await _api.deleteTask(item.id);
    _setTasks(item.conversationId, items);
  }

  Future<void> clearDoneTasks(String conversationId) async {
    final items = await _api.clearDoneTasks(conversationId);
    _setTasks(conversationId, items);
  }

  List<PaymentReminder> remindersFor(String? conversationId) {
    if (conversationId == null) return const [];
    return remindersByChat[conversationId] ?? const [];
  }

  List<PaymentReminder> reminderHistoryFor(String? conversationId) {
    if (conversationId == null) return const [];
    return reminderHistoryByChat[conversationId] ?? const [];
  }

  Future<void> refreshReminderHistory(String conversationId) async {
    try {
      reminderHistoryByChat[conversationId] = await _api.reminderHistory(
        conversationId,
      );
    } catch (_) {
      reminderHistoryByChat[conversationId] = [];
    }
    notifyListeners();
  }

  void _setReminders(String conversationId, List<PaymentReminder> items) {
    remindersByChat[conversationId] = items;
    notifyListeners();
  }

  Future<void> addReminder({
    required String conversationId,
    required String kind,
    int? amountCents,
    required String currency,
    required String direction,
    required String dueDate,
    String note = '',
  }) async {
    final items = await _api.createReminder(
      conversationId: conversationId,
      kind: kind,
      amountCents: amountCents,
      currency: currency,
      direction: direction,
      dueDate: dueDate,
      note: note,
    );
    _setReminders(conversationId, items);
  }

  Future<void> markReminderPaid(PaymentReminder r) async {
    final items = await _api.updateReminder(reminderId: r.id, paid: true);
    _setReminders(r.conversationId, items);
    await refreshReminderHistory(r.conversationId);
  }

  Future<void> snoozeReminder(PaymentReminder r, Duration duration) async {
    final until = DateTime.now().add(duration).toIso8601String();
    final items = await _api.updateReminder(
      reminderId: r.id,
      snoozedUntil: until,
    );
    _setReminders(r.conversationId, items);
  }

  Future<void> updateReminderDetails(
    PaymentReminder r, {
    int? amountCents,
    String? currency,
    String? direction,
    String? dueDate,
    String? note,
  }) async {
    final items = await _api.updateReminder(
      reminderId: r.id,
      amountCents: amountCents,
      currency: currency,
      direction: direction,
      dueDate: dueDate,
      note: note,
    );
    _setReminders(r.conversationId, items);
  }

  Future<void> deleteReminder(PaymentReminder r) async {
    final items = await _api.deleteReminder(r.id);
    _setReminders(r.conversationId, items);
    await refreshReminderHistory(r.conversationId);
  }

  Future<void> toggleTaskPin(TaskItem item) async {
    final items = await _api.updateTask(taskId: item.id, pinned: !item.pinned);
    _setTasks(item.conversationId, items);
  }

  Future<void> unpinTasksFromHeader(String conversationId) async {
    final items = await _api.unpinAllTasks(conversationId);
    _setTasks(conversationId, items);
  }

  Future<void> toggleReminderPin(PaymentReminder r) async {
    final items = await _api.updateReminder(
      reminderId: r.id,
      pinned: !r.pinned,
    );
    _setReminders(r.conversationId, items);
  }

  void _applyReminderLists(
    String conversationId, {
    required List<PaymentReminder> items,
    required List<PaymentReminder> history,
  }) {
    remindersByChat[conversationId] = items;
    reminderHistoryByChat[conversationId] = history;
    notifyListeners();
  }

  Future<void> addPaymentExpense({
    required PaymentReminder payment,
    required String label,
    required int amountCents,
  }) async {
    final result = await _api.createExpense(
      paymentId: payment.id,
      label: label,
      amountCents: amountCents,
    );
    _applyReminderLists(
      payment.conversationId,
      items: result.items,
      history: result.history,
    );
  }

  Future<void> updatePaymentExpense({
    required String conversationId,
    required String expenseId,
    String? label,
    int? amountCents,
  }) async {
    final result = await _api.updateExpense(
      expenseId: expenseId,
      label: label,
      amountCents: amountCents,
    );
    _applyReminderLists(
      conversationId,
      items: result.items,
      history: result.history,
    );
  }

  Future<void> deletePaymentExpense({
    required String conversationId,
    required String expenseId,
  }) async {
    final result = await _api.deleteExpense(expenseId);
    _applyReminderLists(
      conversationId,
      items: result.items,
      history: result.history,
    );
  }

  Future<void> openDm(PrivetUser peer) async {
    final conversation = await _api.openDm(peer.id);
    await refreshInbox();
    await openConversation(conversation.id);
  }

  Future<void> createGroup({
    required String title,
    required List<String> memberIds,
  }) async {
    final conversation = await _api.createGroup(
      title: title,
      memberIds: memberIds,
    );
    await refreshInbox();
    await openConversation(conversation.id);
  }

  Future<List<PrivetUser>> addGroupMember({
    required String conversationId,
    required String userId,
  }) async {
    final members = await _api.addMember(conversationId, userId);
    await refreshInbox();
    notifyListeners();
    return members;
  }

  void _clearChatCache(String conversationId) {
    messagesByChat.remove(conversationId);
    historyLoaded.remove(conversationId);
    _historyLoading.remove(conversationId);
    hasMoreByChat.remove(conversationId);
    loadingOlder.remove(conversationId);
    _pendingWsMessages.remove(conversationId);
    tasksByChat.remove(conversationId);
    taskHistoryByChat.remove(conversationId);
    taskHistoryHasMoreByChat.remove(conversationId);
    taskHistoryLoadingOlder.remove(conversationId);
    remindersByChat.remove(conversationId);
    reminderHistoryByChat.remove(conversationId);
  }

  Future<List<PrivetUser>> removeGroupMember({
    required String conversationId,
    required String userId,
  }) async {
    final members = await _api.removeMember(conversationId, userId);
    final left = userId == user?.id;
    if (left) {
      _clearChatCache(conversationId);
      if (activeConversationId == conversationId) {
        activeConversationId = null;
      }
    }
    await refreshInbox();
    notifyListeners();
    return members;
  }

  Future<void> deleteGroup(String conversationId) async {
    await _api.deleteGroup(conversationId);
    _clearChatCache(conversationId);
    if (activeConversationId == conversationId) {
      activeConversationId = null;
    }
    await refreshInbox();
    notifyListeners();
  }

  Future<void> deleteConversation(String conversationId) async {
    await _api.deleteConversation(conversationId);
    _clearChatCache(conversationId);
    if (activeConversationId == conversationId) {
      activeConversationId = null;
    }
    await refreshInbox();
    notifyListeners();
  }

  Future<void> hideConversation(String conversationId) async {
    await _api.hideConversation(conversationId);
    _clearChatCache(conversationId);
    if (activeConversationId == conversationId) {
      activeConversationId = null;
    }
    await refreshInbox();
    notifyListeners();
  }

  void sendText(
    String body, {
    String? replyToId,
    ReplyPreview? replyTo,
    String? replyQuote,
  }) {
    final chatId = activeConversationId;
    final me = user;
    if (chatId == null || me == null) return;
    final expanded = expandEmoticons(body.trim());
    if (expanded.isEmpty) return;

    // Cancel before the WS send so a trailing throttle cannot fire after.
    stopOutgoingTyping();

    if (expanded.startsWith('#')) {
      unawaited(sendAiCommand(expanded));
      unawaited(clearDraft(chatId));
      return;
    }

    // Bake the sender's default font into the body so the peer renders this
    // message in *my* font, not their own default.
    final text = applyDefaultMessageFont(expanded, chatFontFamily);
    final clientId = _uuid.v4();
    final optimistic = ChatMessage(
      id: clientId,
      conversationId: chatId,
      body: text,
      kind: 'text',
      createdAt: DateTime.now(),
      sender: me,
      replyToId: replyToId,
      replyTo: replyTo,
      pending: true,
    );
    messagesByChat.putIfAbsent(chatId, () => []);
    messagesByChat[chatId] = [...messagesByChat[chatId]!, optimistic];
    notifyListeners();

    _rt.sendMessage(
      conversationId: chatId,
      body: text,
      clientId: clientId,
      replyToId: replyToId,
      replyQuote: replyQuote,
    );
    unawaited(clearDraft(chatId));
  }

  static const String _aiHelp = '''Privet AI

# summarize — unread (shared with chat)
# summarize 40 — last 40 messages (shared)
# <question> — ask about this chat (shared)
# greet [Name] — short English greeting draft

#me summarize — same, but only you see Q+A
#me <question> — private answer only for you

Enable AI in Profile & settings and add your API key.

Examples:
# what did we decide?
#me draft a reply to Mira
# greet Alex''';

  /// `#me …` → private; plain `# …` → shared with the chat.
  static ({bool private, String apiInput, String displayQuestion})
  _parseAiCommandLine(String input) {
    final trimmed = input.trim();
    final me = RegExp(
      r'^#\s*me\b\s*',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (me != null) {
      final rest = trimmed.substring(me.end).trim();
      final apiInput = rest.isEmpty ? '# help' : '# $rest';
      return (private: true, apiInput: apiInput, displayQuestion: trimmed);
    }
    return (private: false, apiInput: trimmed, displayQuestion: trimmed);
  }

  Future<void> sendAiCommand(String input) async {
    final chatId = activeConversationId;
    final me = user;
    if (chatId == null || me == null) return;
    final trimmed = input.trim();
    if (!trimmed.startsWith('#')) return;

    final parsed = _parseAiCommandLine(trimmed);
    final apiCmd = parsed.apiInput.substring(1).trim();
    if (apiCmd.isEmpty || apiCmd.toLowerCase() == 'help' || apiCmd == '?') {
      _appendAiBubble(chatId, _aiHelp);
      return;
    }

    if (!aiEnabled) {
      _appendAiBubble(
        chatId,
        'Privet AI is off. Open Profile & settings, turn it on, '
        'and add an AI (API key + model; OpenAI-compatible needs a base URL).',
      );
      return;
    }
    if (aiApiKey.trim().isEmpty) {
      _appendAiBubble(
        chatId,
        'Add an AI API key in Profile & settings to use AI.',
      );
      return;
    }

    final share = !parsed.private;

    final thinkingId = _uuid.v4();
    _appendAiBubble(
      chatId,
      AiTurnPayload(
        question: parsed.displayQuestion,
        answer: 'Thinking…',
        provider: aiProviderId.isEmpty ? null : aiProviderId,
        model: aiModelId.isEmpty ? null : aiModelId,
        private: parsed.private,
      ).encode(),
      id: thinkingId,
      pending: true,
    );

    try {
      final since = _aiUnreadSince[chatId];
      final res = await _api.aiChat(
        chatId,
        input: parsed.apiInput,
        since: since,
        apiKey: aiApiKey,
        model: aiModel.trim().isEmpty ? null : aiModel.trim(),
        baseUrl: aiBaseUrl.isEmpty ? null : aiBaseUrl,
      );
      final text = (res['text'] as String?)?.trim() ?? '';
      final answer = text.isEmpty ? '(empty reply)' : text;
      final meta = res['meta'];
      String? provider;
      String? model;
      if (meta is Map) {
        provider = meta['provider']?.toString();
        model = meta['model']?.toString();
      }
      provider ??= aiProviderId.isEmpty ? null : aiProviderId;
      model ??= aiModelId.isEmpty ? null : aiModelId;

      final packed = AiTurnPayload(
        question: parsed.displayQuestion,
        answer: answer,
        provider: provider,
        model: model,
        private: parsed.private,
      ).encode();

      if (share) {
        _removeAiBubble(chatId, thinkingId);
        _postChatMessage(chatId: chatId, body: packed, kind: 'ai', sender: me);
      } else {
        _replaceAiBubble(chatId, thinkingId, packed);
      }
    } catch (e) {
      final err = e is ApiException ? e.message : e.toString();
      _replaceAiBubble(
        chatId,
        thinkingId,
        AiTurnPayload(
          question: parsed.displayQuestion,
          answer: err,
          provider: aiProviderId.isEmpty ? null : aiProviderId,
          model: aiModelId.isEmpty ? null : aiModelId,
          private: true,
        ).encode(),
      );
    }
  }

  void _postChatMessage({
    required String chatId,
    required String body,
    required String kind,
    required PrivetUser sender,
  }) {
    final clientId = _uuid.v4();
    final optimistic = ChatMessage(
      id: clientId,
      conversationId: chatId,
      body: body,
      kind: kind,
      createdAt: DateTime.now(),
      sender: sender,
      pending: true,
    );
    messagesByChat.putIfAbsent(chatId, () => []);
    messagesByChat[chatId] = [...messagesByChat[chatId]!, optimistic];
    notifyListeners();
    _rt.sendMessage(
      conversationId: chatId,
      body: body,
      kind: kind,
      clientId: clientId,
    );
  }

  void _appendAiBubble(
    String chatId,
    String body, {
    String? id,
    bool pending = false,
  }) {
    final me = user;
    if (me == null) return;
    final msg = ChatMessage(
      id: id ?? _uuid.v4(),
      conversationId: chatId,
      body: body,
      kind: 'text',
      createdAt: DateTime.now(),
      // Attribute to the asker so the bubble sits on "my" side of the chat.
      sender: me,
      pending: pending,
      aiLocal: true,
    );
    messagesByChat.putIfAbsent(chatId, () => []);
    messagesByChat[chatId] = [...messagesByChat[chatId]!, msg];
    notifyListeners();
  }

  void _replaceAiBubble(String chatId, String id, String body) {
    final list = messagesByChat[chatId];
    if (list == null) return;
    final idx = list.indexWhere((m) => m.id == id);
    if (idx < 0) return;
    final updated = list[idx].copyWith(body: body, pending: false);
    final next = List<ChatMessage>.from(list);
    next[idx] = updated;
    messagesByChat[chatId] = next;
    notifyListeners();
  }

  void _removeAiBubble(String chatId, String id) {
    final list = messagesByChat[chatId];
    if (list == null) return;
    messagesByChat[chatId] = list
        .where((m) => m.id != id)
        .toList(growable: false);
    notifyListeners();
  }

  Future<void> sendMediaBytes({
    required List<int> bytes,
    required String filename,
    required String mimeType,
    String? caption,
    bool asVoice = false,
    String? replyToId,
    ReplyPreview? replyTo,
  }) async {
    await sendMediaAlbum(
      files: [
        PickedBytes(
          bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
          filename: filename,
          mimeType: mimeType,
        ),
      ],
      caption: caption,
      asVoice: asVoice,
      replyToId: replyToId,
      replyTo: replyTo,
    );
  }

  Future<void> sendMediaAlbum({
    required List<PickedBytes> files,
    String? caption,
    bool asVoice = false,
    String? replyToId,
    ReplyPreview? replyTo,
    String? replyQuote,
  }) async {
    final chatId = activeConversationId;
    final me = user;
    if (chatId == null || me == null || files.isEmpty) return;

    stopOutgoingTyping();
    uploading = true;
    error = null;

    // Teams-style optimistic bubble: drop the placeholder into the chat
    // immediately (before bytes finish uploading) so the user sees a "ready
    // box" with a loading animation instead of nothing for 1-2s. The bubble
    // renders that box because its attachments have no mediaUrl yet.
    final clientId = _uuid.v4();
    final body = applyDefaultMessageFont(
      expandEmoticons((caption ?? '').trim()),
      chatFontFamily,
    );
    final placeholderKind = files.length > 1
        ? 'album'
        : (asVoice
            ? 'voice'
            : mediaKindFromMime(
                files.first.mimeType,
                filename: files.first.filename,
              ));
    final placeholder = ChatMessage(
      id: clientId,
      conversationId: chatId,
      body: body,
      kind: placeholderKind,
      attachments: [
        for (final f in files)
          MediaAttachment(
            mediaUrl: '',
            kind: asVoice && files.length == 1
                ? 'voice'
                : mediaKindFromMime(f.mimeType, filename: f.filename),
            mimeType: f.mimeType,
            fileName: f.filename,
            fileSize: f.fileSize > 0 ? f.fileSize : f.bytes.length,
          ),
      ],
      createdAt: DateTime.now(),
      sender: me,
      replyToId: replyToId,
      replyTo: replyTo,
      pending: true,
    );
    messagesByChat.putIfAbsent(chatId, () => []);
    messagesByChat[chatId] = [...messagesByChat[chatId]!, placeholder];
    notifyListeners();

    try {
      final uploaded = <MediaAttachment>[];
      for (var i = 0; i < files.length; i++) {
        final file = files[i];
        final up = await uploadPicked(
          _api,
          file,
          asVoice: asVoice && files.length == 1,
          onProgress: (p) {
            setMediaTransferProgress(clientId, (i + p) / files.length);
          },
        );
        uploaded.add(
          MediaAttachment(
            mediaUrl: up.mediaUrl,
            kind: up.kind,
            mimeType: up.mimeType,
            fileName: up.fileName,
            fileSize: up.fileSize,
          ),
        );
        // The bytes are already on this device — seed the on-device cache
        // before the bubble swaps to the real URL. Both the chat bubble and
        // the shared-media folder render from the same cache key, so the just-
        // sent image appears instantly instead of re-downloading what we just
        // uploaded.
        final absolute = _api.absoluteMediaUrl(up.mediaUrl);
        if (up.kind == 'image' && file.bytes.isNotEmpty) {
          await mediaCacheWarmBytes(absolute, file.bytes);
        } else if (up.kind == 'video') {
          final localPath = file.path;
          if (localPath != null && localPath.isNotEmpty) {
            await videoCacheWarmFile(absolute, localPath);
          } else if (file.bytes.isNotEmpty) {
            await videoCacheWarmBytes(absolute, file.bytes);
          }
        }
      }
      setMediaTransferProgress(clientId, 1);

      final kind = uploaded.length > 1 ? 'album' : uploaded.first.kind;
      final first = uploaded.first;
      final sent = placeholder.copyWith(
        kind: kind,
        mediaUrl: first.mediaUrl,
        mimeType: first.mimeType,
        fileName: first.fileName,
        fileSize: first.fileSize,
        attachments: uploaded,
      );

      // Swap the placeholder for the uploaded version in place (same id, so
      // the server ack later removes/replaces it cleanly).
      final list = List<ChatMessage>.from(messagesByChat[chatId] ?? []);
      final idx = list.indexWhere((m) => m.id == clientId);
      if (idx >= 0) {
        list[idx] = sent;
      } else {
        list.add(sent);
        list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      }
      messagesByChat[chatId] = list;
      notifyListeners();

      _rt.sendMessage(
        conversationId: chatId,
        body: body,
        kind: kind,
        clientId: clientId,
        mediaUrl: first.mediaUrl,
        mimeType: first.mimeType,
        fileName: first.fileName,
        fileSize: first.fileSize,
        replyToId: replyToId,
        replyQuote: replyQuote,
        attachments: uploaded.map((e) => e.toJson()).toList(),
      );
    } catch (e) {
      // Upload failed — drop the placeholder bubble again.
      messagesByChat[chatId] = List<ChatMessage>.from(
        messagesByChat[chatId] ?? [],
      ).where((m) => m.id != clientId).toList();
      error = _friendlyError(e);
    } finally {
      uploading = false;
      notifyListeners();
      // After the pending bubble unmounts — disposing first throws.
      clearMediaTransferProgress(clientId);
    }
  }

  void toggleReaction(String messageId, String emoji) {
    if (user == null) return;
    _rt.toggleReaction(messageId: messageId, emoji: emoji);
  }

  void _replaceMessage(ChatMessage message) {
    final chatId = message.conversationId;
    if (!historyLoaded.contains(chatId)) {
      // Don't invent a one-message cache for chats we haven't loaded.
      final pending = _pendingWsMessages.putIfAbsent(chatId, () => []);
      final idx = pending.indexWhere((m) => m.id == message.id);
      if (idx >= 0) {
        pending[idx] = message;
      } else {
        pending.add(message);
      }
      if (activeConversationId == chatId || _historyLoading.contains(chatId)) {
        unawaited(ensureHistory(chatId).catchError((_) {}));
      }
      return;
    }
    final list = List<ChatMessage>.from(messagesByChat[chatId] ?? []);
    final idx = list.indexWhere((m) => m.id == message.id);
    if (idx >= 0) {
      list[idx] = message;
    } else {
      list.add(message);
      list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    }
    messagesByChat[chatId] = list;
    notifyListeners();
  }

  void notifyTyping() {
    final chatId = activeConversationId;
    if (chatId == null) return;
    // Switching chats must not inherit the previous chat's throttle cool-down.
    if (_typingThrottleChatId != chatId) {
      _typingThrottleChatId = chatId;
      _typingThrottle.reset();
    }
    _typingThrottle(() => _rt.typing(chatId));
  }

  /// Announce typing only while the composer still has content.
  /// Clearing the field after send must not emit a trailing pulse.
  void notifyTypingIfComposing(String text) {
    // Keyboard activity counts as presence (pointer-only was leaving the
    // open-chat badge climbing while the user was actively typing).
    noteUserPresence();
    if (text.trim().isEmpty) {
      stopOutgoingTyping();
      return;
    }
    notifyTyping();
  }

  Future<void> startCall({
    required String mode,
    PrivetUser? peer,
    MediaStream? displayStream,
    MediaStream? localStream,
  }) async {
    final chatId = activeConversationId;
    final me = user;
    if (chatId == null || me == null) {
      await _discardPendingDisplay(displayStream);
      await _discardPendingLocal(localStream);
      return;
    }
    if (callSession != null || ringing != null) {
      error = 'Already in a call';
      await _discardPendingDisplay(displayStream);
      await _discardPendingLocal(localStream);
      notifyListeners();
      return;
    }

    Conversation? chat;
    for (final c in conversations) {
      if (c.id == chatId) chat = c;
    }
    PrivetUser? target = peer ?? chat?.peer;
    if (target == null) {
      error = 'Pick someone to call';
      await _discardPendingDisplay(displayStream);
      await _discardPendingLocal(localStream);
      notifyListeners();
      return;
    }
    if (target.id == me.id) {
      await _discardPendingDisplay(displayStream);
      await _discardPendingLocal(localStream);
      return;
    }

    await _discardPendingDisplay(_pendingDisplayStream);
    await _discardPendingLocal(_pendingLocalStream);
    _pendingDisplayStream = displayStream;
    _pendingLocalStream = localStream;
    _cancelOutgoingWhenRinging = false;

    // Show outgoing UI immediately after Allow — don't wait on WS round-trip
    // (that gap felt like a freeze with the camera already on).
    ringing = ActiveCall(
      call: CallInfo(
        id: 'pending',
        conversationId: chatId,
        mode: mode,
        fromUserId: me.id,
        toUserId: target.id,
      ),
      phase: CallPhase.outgoing,
      peer: target,
      isCaller: true,
      withVideo: mode == 'video',
    );
    callMinimized = false;
    playOutgoingCallSound();
    notifyCall();
    wakeUiAfterMediaDialog();

    _rt.inviteCall(conversationId: chatId, toUserId: target.id, mode: mode);
  }

  Future<void> _discardPendingDisplay([MediaStream? stream]) async {
    final s = stream ?? _pendingDisplayStream;
    if (identical(s, _pendingDisplayStream)) {
      _pendingDisplayStream = null;
    }
    if (s == null) return;
    for (final t in s.getTracks()) {
      await t.stop();
    }
    await s.dispose();
    await stopDisplayCaptureService();
  }

  Future<void> _discardPendingLocal([MediaStream? stream]) async {
    final s = stream ?? _pendingLocalStream;
    if (identical(s, _pendingLocalStream)) {
      _pendingLocalStream = null;
    }
    if (s == null) return;
    for (final t in s.getTracks()) {
      try {
        await t.stop();
      } catch (_) {}
    }
    try {
      await s.dispose();
    } catch (_) {}
  }

  /// Take ownership of the click-time mic/camera stream (caller path).
  MediaStream? _takePendingLocal() {
    final s = _pendingLocalStream;
    _pendingLocalStream = null;
    return s;
  }

  Future<void> acceptIncoming({bool withVideo = true}) async {
    final incoming = ringing;
    final me = user;
    if (incoming == null || me == null) return;
    // Stop ring the instant Accept is pressed — before any await.
    suppressCallTones();

    // Open mic/camera BEFORE signaling accept. If the user denies, stay on
    // the incoming UI — never hang up a call that was never accepted.
    MediaStream? preparedLocal;
    final mode = incoming.call.mode;
    if (mode == 'control') {
      // Dedicated remote control uses [acceptRemoteControl] (picker + inject).
      allowCallTones();
      error =
          'Use Allow control — remote control needs the desktop app and screen capture.';
      notifyListeners();
      return;
    }
    if (mode != 'screen') {
      // Video invites can be answered with camera or audio-only (asymmetric).
      final withCam = mode == 'video' && withVideo;
      try {
        preparedLocal = await navigator.mediaDevices.getUserMedia({
          'audio': true,
          'video': withCam,
        });
      } catch (e) {
        try {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          preparedLocal = await navigator.mediaDevices.getUserMedia({
            'audio': true,
            'video': withCam,
          });
        } catch (e2) {
          if (withCam) {
            // Camera may be exclusively held by another app/browser tab
            // (one physical webcam can't be opened twice on Linux/V4L2).
            // Join with audio only — the camera can be retried from the
            // call screen once it's free.
            try {
              preparedLocal = await navigator.mediaDevices.getUserMedia({
                'audio': true,
                'video': false,
              });
            } catch (e3) {
              error =
                  'Camera/microphone permission is required. Allow access and tap Accept again. ($e3)';
              allowCallTones();
              notifyListeners();
              return;
            }
          } else {
            error =
                'Microphone permission is required. Allow access and tap Accept again. ($e2)';
            allowCallTones();
            notifyListeners();
            return;
          }
        }
      }
      wakeUiAfterMediaDialog();
    }

    // Peer may have hung up while the permission dialog was open.
    if (ringing?.call.id != incoming.call.id) {
      if (preparedLocal != null) {
        for (final t in preparedLocal.getTracks()) {
          await t.stop();
        }
        await preparedLocal.dispose();
      }
      allowCallTones();
      notifyListeners();
      return;
    }

    ringing = null;
    notifyCall();
    wakeUiAfterMediaDialog();
    unawaited(cancelMobileNotification('call:${incoming.call.id}'));
    unawaited(_cancelAndroidIncoming(incoming.call.id));
    _rt.acceptCall(incoming.call.id);
    await _beginSession(
      call: incoming.call,
      peer: incoming.peer,
      isCaller: false,
      preparedLocal: preparedLocal,
      wantLocalVideo: mode == 'video' && withVideo,
    );
  }

  /// Accept a dedicated remote-control invite after the host picked a display
  /// and confirmed OS inject is available.
  Future<void> acceptRemoteControl({required MediaStream displayStream}) async {
    final incoming = ringing;
    final me = user;
    if (incoming == null || me == null) {
      for (final t in displayStream.getTracks()) {
        await t.stop();
      }
      await displayStream.dispose();
      return;
    }
    if (incoming.call.mode != 'control') {
      for (final t in displayStream.getTracks()) {
        await t.stop();
      }
      await displayStream.dispose();
      return;
    }
    suppressCallTones();
    ringing = null;
    notifyCall();
    wakeUiAfterMediaDialog();
    unawaited(_cancelAndroidIncoming(incoming.call.id));
    _rt.acceptCall(incoming.call.id);
    await _beginSession(
      call: incoming.call,
      peer: incoming.peer,
      isCaller: false,
      preparedDisplay: displayStream,
      wantLocalVideo: false,
    );
  }

  void rejectIncoming() {
    final incoming = ringing;
    if (incoming == null) return;
    stopAllCallSounds();
    allowCallTones();
    unawaited(cancelMobileNotification('call:${incoming.call.id}'));
    unawaited(_cancelAndroidIncoming(incoming.call.id));
    _rt.rejectCall(incoming.call.id);
    ringing = null;
    callMinimized = false;
    notifyCall();
  }

  Future<void> endCall({bool local = false}) async {
    final session = callSession;
    final ring = ringing;
    stopAllCallSounds();
    allowCallTones();
    // Clear before await so a racing call.ended cannot touch a half-disposed session.
    if (session != null) {
      callSession = null;
      session.removeListener(notifyCall);
      _rt.hangupCall(session.call.id, toUserId: session.peerId);
    }
    if (ring != null && local) {
      if (ring.call.id == 'pending') {
        // Invite may still be in flight — reject the real id when it arrives.
        _cancelOutgoingWhenRinging = true;
      } else {
        _rt.rejectCall(ring.call.id);
      }
      ringing = null;
    }
    callMinimized = false;
    resetMiniCallLayout();
    await _discardPendingLocal();
    await _discardPendingDisplay();
    if (session != null) {
      await session.disposeSession();
    }
    _clearPendingRemoteControl();
    notifyCall();
  }

  /// Peer/server hangup: release media before the messenger rebuilds over
  /// live WebRTC textures (that hitch felt like Privet freezing on Linux).
  Future<void> _handleCallEnded(String? callId) async {
    // #region agent log
    agentDebugLog(
      hypothesisId: 'H4',
      location: 'state.dart:_handleCallEnded',
      message: 'call.ended begin',
      data: {'callId': callId, 'hadSession': callSession != null},
    );
    final sw = Stopwatch()..start();
    // #endregion
    stopAllCallSounds();
    allowCallTones();
    // Always drop any cold-start stash so a later reopen cannot revive this call.
    unawaited(_clearPendingIncomingCallStash());
    if (callId == null || ringing?.call.id == callId) {
      if (ringing != null) {
        unawaited(cancelMobileNotification('call:${ringing!.call.id}'));
        unawaited(_cancelAndroidIncoming(ringing!.call.id));
      }
      ringing = null;
    } else if (callId != null && callId.isNotEmpty) {
      // Not our in-app ring, but still dismiss the native heads-up for this id
      // (answered elsewhere while the overlay was not shown).
      unawaited(cancelMobileNotification('call:$callId'));
      unawaited(_cancelAndroidIncoming(callId));
    }
    final ended = callSession;
    if (ended != null && (callId == null || ended.call.id == callId)) {
      callSession = null;
      ended.removeListener(notifyCall);
      await ended.disposeSession();
    }
    await _discardPendingDisplay();
    await _discardPendingLocal();
    callMinimized = false;
    resetMiniCallLayout();
    _clearPendingRemoteControl();
    // #region agent log
    agentDebugLog(
      hypothesisId: 'H4',
      location: 'state.dart:_handleCallEnded',
      message: 'call.ended end',
      data: {'elapsedMs': sw.elapsedMilliseconds},
    );
    // #endregion
    notifyCall();
  }

  Future<void> _beginSession({
    required CallInfo call,
    required PrivetUser peer,
    required bool isCaller,
    MediaStream? preparedLocal,
    MediaStream? preparedDisplay,
    bool? wantLocalVideo,
  }) async {
    final me = user;
    // Caller: use the stream opened on the video/audio icon click.
    final local = preparedLocal ?? (isCaller ? _takePendingLocal() : null);
    if (me == null) {
      if (local != null) {
        for (final t in local.getTracks()) {
          await t.stop();
        }
        await local.dispose();
      }
      if (preparedDisplay != null) {
        for (final t in preparedDisplay.getTracks()) {
          await t.stop();
        }
        await preparedDisplay.dispose();
      }
      return;
    }
    // Connected — never allow ring/ringback to restart for this call.
    suppressCallTones();
    // Caller screen share uses the pending click-time stream; control host
    // passes [preparedDisplay] explicitly as the callee.
    final prepared =
        preparedDisplay ?? (isCaller ? _pendingDisplayStream : null);
    if (preparedDisplay == null && isCaller) {
      _pendingDisplayStream = null;
    } else if (identical(prepared, _pendingDisplayStream)) {
      _pendingDisplayStream = null;
    }
    if (prepared != null) {
      await stripDisplayAudioTracks(prepared);
    }
    // Prefer explicit choice; otherwise infer from prepared stream / mode.
    final sendVideo =
        wantLocalVideo ??
        (call.mode == 'video' &&
            (local?.getVideoTracks().isNotEmpty == true || local == null));
    final session = CallSession(
      rt: _rt,
      api: _api,
      selfId: me.id,
      call: call,
      peer: peer,
      isCaller: isCaller,
      preparedDisplay: prepared,
      preparedLocal: local,
      wantLocalVideo: sendVideo,
    );
    callSession = session;
    // #region agent log
    agentDebugSetHasCall(true);
    agentDebugLog(
      hypothesisId: 'H4',
      location: 'state.dart:_beginSession',
      message: 'call session started',
      data: {'mode': call.mode, 'callId': call.id},
    );
    // #endregion
    session.addListener(notifyCall);
    notifyListeners();
    try {
      await session.init();
      if (!session.ready) {
        throw StateError(session.error ?? 'Media not ready');
      }
      // Drop session if hangup raced during init.
      if (!identical(callSession, session)) return;
      suppressCallTones();
      // Keep the newly connected media view mounted. Auto-minimizing a screen
      // call remounted RTCVideoView immediately after its first frame; mobile
      // and PWA renderers often kept the old camera frame or froze white.
      // The presenter can still minimize explicitly after verifying the share.
      callMinimized = false;
      // Skip connect beep while sharing — it can feed into tab/system capture.
      if (!session.isSharingLocally) {
        playCallConnectedSound();
      }
      _applyPendingRemoteControl(session);
      notifyCall();
    } catch (e) {
      error = 'Could not start media: $e';
      _rt.hangupCall(call.id, toUserId: peer.id);
      session.removeListener(notifyCall);
      await session.disposeSession();
      if (identical(callSession, session)) {
        callSession = null;
      }
      callMinimized = false;
      allowCallTones();
      notifyListeners();
    }
  }

  /// Control grant/deny can race ahead of [CallSession] creation on the
  /// controller — stash and apply once the session exists.
  String? _pendingControlEventCallId;
  String? _pendingControlEventType; // grant | deny
  String? _pendingControlEventReason;

  void _clearPendingRemoteControl() {
    _pendingControlEventCallId = null;
    _pendingControlEventType = null;
    _pendingControlEventReason = null;
  }

  void _stashPendingRemoteControl({
    required String? callId,
    required String type,
    String? reason,
  }) {
    _pendingControlEventCallId = callId;
    _pendingControlEventType = type;
    _pendingControlEventReason = reason;
  }

  void _applyPendingRemoteControl(CallSession session) {
    if (_pendingControlEventCallId != null &&
        _pendingControlEventCallId != session.call.id) {
      return;
    }
    final type = _pendingControlEventType;
    if (type == null) return;
    final reason = _pendingControlEventReason;
    _clearPendingRemoteControl();
    if (type == 'grant') {
      session.remoteControl?.onPeerGrant();
    } else if (type == 'deny') {
      session.remoteControl?.onPeerDeny(reason);
    }
  }

  Future<void> _onIncomingMessage(Map<String, dynamic> event) async {
    if (DesktopTray.isSupported) {
      await refreshDesktopFocusState();
    }

    final message = ChatMessage.fromJson(
      event['message'] as Map<String, dynamic>,
    );
    final clientId = event['clientId'] as String?;
    final chatId = message.conversationId;
    var isNew = true;
    if (!historyLoaded.contains(chatId)) {
      final pending = _pendingWsMessages.putIfAbsent(chatId, () => []);
      if (clientId != null) {
        pending.removeWhere((m) => m.id == clientId);
      }
      isNew = !pending.any((m) => m.id == message.id);
      if (isNew) pending.add(message);
      // Keep optimistic local rows (active send) in sync without marking loaded.
      if (messagesByChat.containsKey(chatId)) {
        final list = List<ChatMessage>.from(messagesByChat[chatId]!);
        final optimisticIdx =
            clientId == null ? -1 : list.indexWhere((m) => m.id == clientId);
        if (optimisticIdx >= 0) {
          final existingServer = list.indexWhere((m) => m.id == message.id);
          if (existingServer >= 0 && existingServer != optimisticIdx) {
            list.removeAt(optimisticIdx);
          } else {
            list[optimisticIdx] = message;
          }
        } else if (!list.any((m) => m.id == message.id)) {
          list.add(message);
          list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
        }
        messagesByChat[chatId] = list;
      }
      // Only fetch history if this chat is open / already loading — never
      // invent a one-message cache for background chats.
      if (activeConversationId == chatId || _historyLoading.contains(chatId)) {
        unawaited(ensureHistory(chatId).catchError((_) {}));
      }
    } else {
      final list = List<ChatMessage>.from(messagesByChat[chatId] ?? []);
      // Prefer in-place swap of the optimistic row so the bubble keeps its
      // list slot (avoids a remove+append jerk on own sends).
      final optimisticIdx =
          clientId == null ? -1 : list.indexWhere((m) => m.id == clientId);
      if (optimisticIdx >= 0) {
        final existingServer = list.indexWhere((m) => m.id == message.id);
        if (existingServer >= 0 && existingServer != optimisticIdx) {
          list.removeAt(optimisticIdx);
          isNew = false;
        } else {
          list[optimisticIdx] = message;
          isNew = true;
        }
      } else {
        isNew = !list.any((m) => m.id == message.id);
        if (isNew) {
          list.add(message);
        }
      }
      messagesByChat[chatId] = list;
    }
    final active = activeConversationId == chatId;
    final fromSelf = message.sender.id == user?.id;
    if (!fromSelf) {
      _lastPeerMessageAt[_peerMessageKey(chatId, message.sender.id)] =
          DateTime.now();
      _clearPeerTyping(chatId, onlyUserId: message.sender.id);
    }
    final viewingHere =
        active && chatSurfaceMounted && !documentHidden && documentHasFocus;
    if (!fromSelf) {
      final idx = conversations.indexWhere((c) => c.id == chatId);
      if (idx >= 0) {
        if (viewingHere && _userRecentlyPresent) {
          conversations[idx] = conversations[idx].copyWith(
            unreadCount: 0,
            lastMessage: message,
          );
        } else if (isNew) {
          // Only bump on first delivery — duplicate WS events must not
          // inflate the badge, or it later snaps to 0 and feels random.
          final c = conversations[idx];
          conversations[idx] = c.copyWith(
            unreadCount: c.unreadCount + 1,
            lastMessage: message,
          );
        } else {
          conversations[idx] = conversations[idx].copyWith(
            lastMessage: message,
          );
        }
      }
      // Always ding on every new incoming message (mute is the only off switch).
      // Server sets playSound:false on non-primary sockets so multi-tab /
      // multi-browser logins for the same user only ding once.
      if (isNew &&
          event['playSound'] != false &&
          message.kind != 'call' &&
          message.kind != 'task_event') {
        var muted = false;
        for (final c in conversations) {
          if (c.id == chatId) {
            muted = c.muted;
            break;
          }
        }
        // Mobile background/killed: FCM channel plays Privet's ding. Playing
        // here too would double with the OS notification sound.
        if (!muted &&
            soundEnabled &&
            (!_isMobilePlatform || mobileAppInForeground)) {
          playMessageSound(messageId: message.id);
        }
      }
    } else {
      final idx = conversations.indexWhere((c) => c.id == chatId);
      if (idx >= 0) {
        conversations[idx] = conversations[idx].copyWith(lastMessage: message);
      }
    }
    // Promote the chat without a full HTTP inbox refetch.
    final existingIdx = conversations.indexWhere((c) => c.id == chatId);
    if (existingIdx < 0) {
      _scheduleInboxReconcile();
    } else if (existingIdx > 0) {
      final updated = conversations.removeAt(existingIdx);
      conversations.insert(0, updated);
    }
    notifyChatAndInbox();
    warmRecentMedia();
    if (viewingHere && _userRecentlyPresent && !fromSelf) {
      _scheduleFocusedRead();
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    switch (event['type']) {
      case 'presence':
        online
          ..clear()
          ..addAll(((event['online'] as List?) ?? []).cast<String>());
        _mergeLastSeen(event['lastSeen']);
        notifyInbox();
      case 'conversation.upsert':
        refreshInbox();
      case 'conversation.removed':
        final removedId = event['conversationId'] as String?;
        if (removedId != null) {
          _clearChatCache(removedId);
          if (activeConversationId == removedId) {
            activeConversationId = null;
          }
          refreshInbox();
        }
      case 'members.changed':
        refreshInbox();
      case 'tasks.updated':
        final taskChatId = event['conversationId'] as String?;
        if (taskChatId != null) {
          final raw = (event['items'] as List?) ?? const [];
          tasksByChat[taskChatId] = raw
              .map((e) => TaskItem.fromJson(e as Map<String, dynamic>))
              .toList();
          // Keep the History view in sync too: a task may have been marked
          // done (moves in) or restored (moves back out).
          unawaited(refreshTaskHistory(taskChatId));
          notifyListeners();
        }
      case 'reminders.updated':
        final remChatId = event['conversationId'] as String?;
        if (remChatId != null) {
          final raw = (event['items'] as List?) ?? const [];
          remindersByChat[remChatId] = raw
              .map((e) => PaymentReminder.fromJson(e as Map<String, dynamic>))
              .toList();
          unawaited(refreshReminderHistory(remChatId));
          notifyListeners();
        }
      case 'message':
        unawaited(_onIncomingMessage(event));
      case 'message.updated':
        final updated = ChatMessage.fromJson(
          event['message'] as Map<String, dynamic>,
        );
        _replaceMessage(updated);
      case 'conversation.read':
        final chatId = event['conversationId'] as String?;
        final readerId = event['userId'] as String?;
        final readAtRaw = event['lastReadAt'] as String?;
        final readMsgId = event['lastReadMessageId'] as String?;
        if (chatId == null || readerId == null) return;
        final readAt = parseServerUtc(readAtRaw);
        final idx = conversations.indexWhere((c) => c.id == chatId);
        if (idx < 0) return;
        final c = conversations[idx];
        if (readerId == user?.id) {
          conversations[idx] = c.copyWith(
            unreadCount: 0,
            lastReadAt: readAt ?? c.lastReadAt,
          );
          dismissDesktopNotification(chatId);
        } else if (!c.isGroup) {
          conversations[idx] = c.copyWith(
            peerLastReadAt: readAt ?? c.peerLastReadAt,
          );
        } else {
          final reads = List<MemberRead>.from(c.memberReads);
          final rIdx = reads.indexWhere((r) => r.userId == readerId);
          final next = MemberRead(
            userId: readerId,
            lastReadAt: readAt,
            lastReadMessageId: readMsgId,
          );
          if (rIdx >= 0) {
            reads[rIdx] = next;
          } else {
            reads.add(next);
          }
          conversations[idx] = c.copyWith(memberReads: reads);
        }
        notifyListeners();
      case 'notify':
        final chatId = event['conversationId'] as String?;
        if (chatId == null) return;
        var isMuted = false;
        for (final c in conversations) {
          if (c.id == chatId) {
            isMuted = c.muted;
            break;
          }
        }
        if (isMuted || !notificationsEnabled) return;
        // Phones: still post when backgrounded — HyperOS often swallows the
        // FCM banner while the process is alive, so WS is the reliable path.
        if (shouldSuppressMobileNotification(
          'msg:${event['messageId'] ?? chatId}',
        )) {
          return;
        }
        // Sound plays on the `message` event (every incoming). Notify is
        // OS toast only — no focus/viewing gates.
        if (_isMobilePlatform) {
          // Use the shared FCM-local notification path so tap payloads match
          // [_handleMobilePushPayload] (opens the chat + brings MainActivity
          // forward). The desktop FreeDesktop path stays on showWebNotification.
          unawaited(
            showMobileNotification(
              title: (event['title'] as String?) ?? 'Privet',
              body: (event['body'] as String?) ?? 'New message',
              tag: 'chat:$chatId',
              payload: encodeNotificationPayload({
                'type': 'message',
                'conversationId': chatId,
                if (event['messageId'] != null)
                  'messageId': '${event['messageId']}',
              }),
            ),
          );
        } else {
          showWebNotification(
            title: (event['title'] as String?) ?? 'Privet',
            body: (event['body'] as String?) ?? 'New message',
            tag: chatId,
            onClick: () => openConversation(chatId),
          );
        }
      case 'typing':
        final chatId = event['conversationId'] as String?;
        final typerId = event['userId'] as String?;
        if (chatId == null || typerId == null || typerId == user?.id) {
          return;
        }
        _setPeerTyping(chatId, typerId);
      case 'auth.ok':
        online
          ..clear()
          ..addAll(((event['online'] as List?) ?? []).cast<String>());
        _mergeLastSeen(event['lastSeen']);
        notifyListeners();
      case 'call.ringing':
        final call = CallInfo.fromJson(event['call'] as Map<String, dynamic>);
        if (_cancelOutgoingWhenRinging) {
          _cancelOutgoingWhenRinging = false;
          _rt.rejectCall(call.id);
          unawaited(_discardPendingLocal());
          unawaited(_discardPendingDisplay());
          ringing = null;
          notifyCall();
          return;
        }
        PrivetUser? peer = ringing?.isCaller == true ? ringing!.peer : null;
        for (final u in directory) {
          if (u.id == call.toUserId) peer = u;
        }
        peer ??= PrivetUser(
          id: call.toUserId,
          handle: '',
          displayName: 'Peer',
          avatarHue: 160,
        );
        final alreadyOutgoing = ringing?.isCaller == true;
        ringing = ActiveCall(
          call: call,
          phase: CallPhase.outgoing,
          peer: peer,
          isCaller: true,
          withVideo: call.mode != 'audio',
        );
        callMinimized = false;
        // Skip restart when we already started tone in startCall.
        // Display capture strips audio tracks, so classical ringback won't
        // leak into the shared stream after accept (suppressCallTones stops it).
        if (!alreadyOutgoing) {
          playOutgoingCallSound();
          _flashDesktopWindowForCall();
        }
        notifyCall();
      case 'call.incoming':
        final call = CallInfo.fromJson(event['call'] as Map<String, dynamic>);
        final from = PrivetUser.fromJson(event['from'] as Map<String, dynamic>);
        ringing = ActiveCall(
          call: call,
          phase: CallPhase.incoming,
          peer: from,
          isCaller: false,
          withVideo: call.mode != 'audio', // video | screen show as media call
        );
        callMinimized = false;
        if (_isMobilePlatform &&
            defaultTargetPlatform == TargetPlatform.android &&
            !mobileAppInForeground) {
          // Native Teams-style ring: full-screen over the lock screen (or a
          // call heads-up with Answer/Decline when unlocked). The in-app
          // overlay covers the foreground case.
          unawaited(_showAndroidIncomingRing(call, from));
        } else {
          startIncomingCallSound();
          _flashDesktopWindowForCall();
        }
        // On phones the FCM push owns the incoming-call notification + full
        // screen intent while backgrounded; the in-app overlay covers the
        // foreground case. Web/desktop still use the OS notification here.
        if (notificationsEnabled &&
            !mobileAppInForeground &&
            !_isMobilePlatform) {
          showWebNotification(
            title: '${from.displayName} is calling',
            body: call.mode == 'audio'
                ? 'Incoming audio call'
                : 'Incoming call',
            tag: 'call-${call.id}',
            isCall: true,
          );
        }
        notifyCall();
      case 'call.accepted':
        final callId = event['callId'] as String?;
        final ring = ringing;
        // Both sides get this — hard-stop ring/ringback immediately.
        suppressCallTones();
        if (ring != null &&
            ring.isCaller &&
            (callId == null || ring.call.id == callId)) {
          ringing = null;
          notifyCall();
          // Reuse mic/camera opened on the call-icon click — no second prompt.
          final local = _takePendingLocal();
          unawaited(
            _beginSession(
              call: ring.call,
              peer: ring.peer,
              isCaller: true,
              preparedLocal: local,
            ),
          );
        } else if (ring != null &&
            !ring.isCaller &&
            (callId == null || ring.call.id == callId)) {
          // Callee on this device: acceptIncoming clears ringing before the
          // WS accept is sent. If we're still ringing here, another device
          // answered — stop the local ring (phone while PC took the call).
          if (callSession == null) {
            unawaited(cancelMobileNotification('call:${ring.call.id}'));
            unawaited(_cancelAndroidIncoming(ring.call.id));
            unawaited(_clearPendingIncomingCallStash());
          }
          ringing = null;
          notifyCall();
        } else if (ring != null && ring.isCaller) {
          ringing = null;
          notifyCall();
        }
      case 'call.share_stopped':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null) return;
        if (callId != null && callId != session.call.id) return;
        session.clearRemoteShare();
        notifyListeners();
      case 'call.share_started':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null) return;
        if (callId != null && callId != session.call.id) return;
        session.onPeerShareStarted(
          controllable: event['controllable'] == true,
          controlPlatform: (event['controlPlatform'] as String?)?.trim() ?? '',
          controlBackend: (event['controlBackend'] as String?)?.trim() ?? '',
          controlDetail: (event['controlDetail'] as String?)?.trim() ?? '',
        );
        notifyListeners();
      case 'call.control_request':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null) return;
        if (callId != null && callId != session.call.id) return;
        session.remoteControl?.onPeerRequest();
        notifyListeners();
      case 'call.control_grant':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null || session.remoteControl == null) {
          _stashPendingRemoteControl(callId: callId, type: 'grant');
          return;
        }
        if (callId != null && callId != session.call.id) return;
        session.remoteControl?.onPeerGrant();
        notifyListeners();
      case 'call.control_deny':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null || session.remoteControl == null) {
          _stashPendingRemoteControl(
            callId: callId,
            type: 'deny',
            reason: event['reason'] as String?,
          );
          return;
        }
        if (callId != null && callId != session.call.id) return;
        session.remoteControl?.onPeerDeny(event['reason'] as String?);
        notifyCall();
      case 'call.control_revoke':
        final callId = event['callId'] as String?;
        final session = callSession;
        if (session == null) return;
        if (callId != null && callId != session.call.id) return;
        unawaited(session.remoteControl?.onPeerRevoke());
        notifyCall();
      case 'call.ended':
        unawaited(_handleCallEnded(event['callId'] as String?));
      case 'call.offer':
        final session = callSession;
        if (session == null) return;
        if (event['callId'] != session.call.id) return;
        suppressCallTones();
        final sdp = event['sdp'] as Map<String, dynamic>?;
        if (sdp != null) session.handleRemoteOffer(sdp);
      case 'call.answer':
        final session = callSession;
        if (session == null) return;
        if (event['callId'] != session.call.id) return;
        suppressCallTones();
        final sdp = event['sdp'] as Map<String, dynamic>?;
        if (sdp != null) session.handleRemoteAnswer(sdp);
      case 'call.ice':
        final session = callSession;
        if (session == null) return;
        if (event['callId'] != session.call.id) return;
        final candidate = event['candidate'] as Map<String, dynamic>?;
        if (candidate != null) session.handleIce(candidate);
    }
  }

  void _onTabVisible() {
    if (documentHidden || !documentHasFocus) return;
    // Desktop window regained focus / shown from the tray. A socket that idled
    // in the background may be half-open, so re-verify it and pull the inbox —
    // unread count, tray red dot and toasts must not wait for the user to poke
    // the app. Throttled so rapid focus toggles do not hammer HTTP.
    final token = _api.token;
    if (user != null && token != null) {
      final now = DateTime.now();
      final last = _lastVisibleResyncAt;
      if (last == null || now.difference(last) > const Duration(seconds: 5)) {
        _lastVisibleResyncAt = now;
        unawaited(_rt.ensureConnected(token));
        unawaited(_resyncAfterReconnect());
      }
    }
    final id = activeConversationId;
    if (id == null || user == null || !chatSurfaceMounted) return;
    if (!_userRecentlyPresent) return;
    final idx = conversations.indexWhere((c) => c.id == id);
    if (idx >= 0 && conversations[idx].unreadCount > 0) {
      conversations[idx] = conversations[idx].copyWith(unreadCount: 0);
      notifyListeners();
    }
    _markRead(id, reason: 'tabVisible');
  }

  /// Pull the inbox after the socket (re)connects and raise the OS toast/chime
  /// for anything that landed during the dead window — WS events from the gap
  /// are gone, so the unread delta is the only signal we get.
  Future<void> _resyncAfterReconnect({bool forceActiveHistory = false}) async {
    if (_resyncingAfterReconnect) {
      _resyncAgainAfterReconnect = true;
      return;
    }
    _resyncingAfterReconnect = true;
    try {
      do {
        _resyncAgainAfterReconnect = false;
        await _resyncAfterReconnectOnce(forceActiveHistory: forceActiveHistory);
      } while (_resyncAgainAfterReconnect);
    } finally {
      _resyncingAfterReconnect = false;
    }
  }

  Future<void> _resyncAfterReconnectOnce({
    required bool forceActiveHistory,
  }) async {
    final before = <String, int>{
      for (final c in conversations) c.id: c.unreadCount,
    };
    // The open chat is what the user sees first. Refresh it even when the inbox
    // request below fails, so a lonely /users or /conversations error can never
    // leave the visible messages stale.
    if (forceActiveHistory) {
      final active = activeConversationId;
      if (active != null) {
        await _resyncHistory(active);
      }
    }
    var refreshed = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await refreshInbox().timeout(_syncTimeout);
        refreshed = true;
        break;
      } catch (_) {
        if (attempt == 2) return;
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      }
    }
    if (!refreshed) return;
    final backgrounded = documentHidden || !documentHasFocus;
    for (final c in conversations) {
      final last = c.lastMessage;
      if (last == null || c.muted) continue;
      if (last.sender.id == user?.id) continue;
      final had = before[c.id];
      final gained = had == null ? c.unreadCount > 0 : c.unreadCount > had;
      if (!gained) continue;
      // Already looking at that chat in a focused window — no need to shout.
      if (activeConversationId == c.id && !backgrounded) continue;
      if (soundEnabled &&
          (!_isMobilePlatform || mobileAppInForeground)) {
        playMessageSound(messageId: last.id);
      }
      if (!notificationsEnabled) continue;
      // Phones backgrounded: FCM owns the OS toast (+ channel ding).
      if (_isMobilePlatform && !mobileAppInForeground) continue;
      final senderName = last.sender.displayName.isNotEmpty
          ? last.sender.displayName
          : (last.sender.handle.isNotEmpty
                ? '@${last.sender.handle}'
                : 'Privet');
      showWebNotification(
        title: c.isGroup ? c.title : senderName,
        body: _notificationPreview(last),
        tag: c.id,
        onClick: () => openConversation(c.id),
      );
    }
  }

  static String _notificationPreview(ChatMessage message) {
    switch (message.kind) {
      case 'text':
      case 'ai':
        return message.body.length > 140
            ? message.body.substring(0, 140)
            : message.body;
      case 'image':
        return '📷 Photo';
      case 'video':
        return '🎬 Video';
      case 'voice':
        if (message.body.trim().isNotEmpty) {
          final body = message.body.trim();
          return body.length > 140 ? body.substring(0, 140) : body;
        }
        return '🎤 Voice message';
      case 'audio':
        return '🎵 Audio';
      case 'album':
        return '📎 Album';
      default:
        return message.fileName ?? '📎 File';
    }
  }

  void clearActiveConversation() {
    activeConversationId = null;
    typingUserId = null;
    emojiPanelOpen = false;
    notifyShell();
    notifyChatAndInbox();
  }

  void _mergeLastSeen(dynamic raw) {
    if (raw is! Map) return;
    for (final entry in raw.entries) {
      final at = parseServerUtc(entry.value);
      if (at != null) lastSeen['${entry.key}'] = at;
    }
  }

  @override
  void dispose() {
    _focusedReadTimer?.cancel();
    _inboxReconcileTimer?.cancel();
    _typingThrottle.cancel();
    for (final t in _typingClearTimers.values) {
      t.cancel();
    }
    _typingClearTimers.clear();
    _lastPeerMessageAt.clear();
    _disposeVisibility?.call();
    _disposeVisibility = null;
    callSession?.disposeSession();
    _rt.disconnect();
    LowResourceAutoDetect.cancel();
    sessionTick.dispose();
    shellTick.dispose();
    inboxTick.dispose();
    chatTick.dispose();
    typingTick.dispose();
    callTick.dispose();
    super.dispose();
  }
}
