import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:neom_audio_player/audio_player_invoker.dart';
import 'package:neom_audio_player/data/implementations/casete_hive_controller.dart';
import 'package:neom_audio_player/domain/use_cases/ephemeral_audio_service.dart';
import 'package:neom_audio_player/neom_audio_handler.dart';
import 'package:neom_audio_player/utils/constants/audio_player_constants.dart';
import 'package:neom_core/domain/model/app_media_item.dart';
import 'package:neom_core/domain/use_cases/app_hive_service.dart';
import 'package:neom_core/domain/use_cases/audio_player_invoker_service.dart';
import 'package:neom_core/utils/enums/app_media_source.dart';
import 'package:neom_core/utils/enums/media_item_type.dart';
import 'package:neom_core/utils/enums/subscription_level.dart';
import 'package:neom_core/utils/enums/user_role.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sint/sint.dart';
import 'package:vrlizate_core/vrlizate_core.dart';

import '../auth/vr_ecosystem_session.dart';

/// Entitlement snapshot evaluated for Gigmeout's freemium listening timer.
class VrGigmeoutEntitlement {
  const VrGigmeoutEntitlement({
    required this.isAuthenticated,
    required this.hasUnlimitedSubscription,
  });

  final bool isAuthenticated;
  final bool hasUnlimitedSubscription;
}

/// Persistence seam for daily freemium listening seconds (resets daily).
abstract interface class VrGigmeoutTrialQuotaStore {
  Future<int> loadDailyUsedSeconds(DateTime now);
  Future<void> saveDailyUsedSeconds(
    DateTime now,
    int totalSeconds, {
    int deltaSeconds = 0,
  });
}

/// Low-level audio playback seam allowing [NeomVrGigmeoutDeckService] to use
/// `neom_audio_player` (`NeomAudioHandler` / `AudioPlayerInvoker`) in
/// production and deterministic fakes in unit/widget tests.
abstract interface class VrGigmeoutAudioBackend {
  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<void> get completedStream;

  Future<void> playTrack(
    VrMusicTrack track, {
    required bool Function() isAuthorized,
  });
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  void dispose();
}

/// Default persistence store backed by `SharedPreferences` with best-effort
/// synchronization to `neom_audio_player`'s [CaseteTrialUsageManager] (Hive).
class SharedPrefsGigmeoutQuotaStore implements VrGigmeoutTrialQuotaStore {
  static const String _dayKey = 'vrlizate_gigmeout_daily_trial_day_v1';
  static const String _usedKey = 'vrlizate_gigmeout_daily_trial_used_sec_v1';

  static String _formatDay(DateTime dt) =>
      '${dt.year.toString().padLeft(4, '0')}-'
      '${dt.month.toString().padLeft(2, '0')}-'
      '${dt.day.toString().padLeft(2, '0')}';

  @override
  Future<int> loadDailyUsedSeconds(DateTime now) async {
    final today = _formatDay(now);
    int prefsUsage = 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      final storedDay = prefs.getString(_dayKey);
      if (storedDay == today) {
        prefsUsage = (prefs.getInt(_usedKey) ?? 0).clamp(0, 86400);
      } else {
        await prefs.setString(_dayKey, today);
        await prefs.setInt(_usedKey, 0);
      }
    } catch (_) {
      prefsUsage = 0;
    }

    int hiveUsage = 0;
    if (Sint.isRegistered<AppHiveService>()) {
      try {
        hiveUsage = (await CaseteTrialUsageManager().getDailyTrialUsage())
            .clamp(0, 86400);
      } catch (_) {
        hiveUsage = 0;
      }
    }
    return math.max(prefsUsage, hiveUsage);
  }

  @override
  Future<void> saveDailyUsedSeconds(
    DateTime now,
    int totalSeconds, {
    int deltaSeconds = 0,
  }) async {
    final today = _formatDay(now);
    final clamped = totalSeconds.clamp(0, 86400);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_dayKey, today);
      await prefs.setInt(_usedKey, clamped);
    } catch (_) {
      // Non-fatal in headless tests or restricted storage environments.
    }
    if (deltaSeconds > 0 && Sint.isRegistered<AppHiveService>()) {
      try {
        CaseteTrialUsageManager().increaseDailyTrialUsage(deltaSeconds);
      } catch (_) {}
    }
  }
}

/// Production audio backend delegating to Open Neom's `neom_audio_player`
/// (`AudioPlayerInvokerService` + `NeomAudioHandler`), so audio survives route
/// navigation, triggers lockscreen/headset controls, and automatically ducks
/// VRlizate's ambient soundscapes via `AudioHandlerService.isPlaying`.
class NeomAudioPlayerGigmeoutBackend implements VrGigmeoutAudioBackend {
  NeomAudioPlayerGigmeoutBackend({AudioPlayerInvokerService? invoker})
    : _injectedInvoker = invoker;

  final AudioPlayerInvokerService? _injectedInvoker;
  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration?>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _bufferingController = StreamController<bool>.broadcast();
  final _completedController = StreamController<void>.broadcast();

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<ProcessingState>? _stateSub;
  NeomAudioHandler? _attachedHandler;
  EphemeralAudioGrant? _activeGrant;
  int _grantSequence = 0;
  bool _disposed = false;

  static Future<void>? _hiveInitFuture;

  @override
  Stream<Duration> get positionStream => _positionController.stream;
  @override
  Stream<Duration?> get durationStream => _durationController.stream;
  @override
  Stream<bool> get playingStream => _playingController.stream;
  @override
  Stream<bool> get bufferingStream => _bufferingController.stream;
  @override
  Stream<void> get completedStream => _completedController.stream;

  AudioPlayerInvokerService _resolveInvoker() {
    if (_injectedInvoker != null) return _injectedInvoker;
    if (!Sint.isRegistered<AudioPlayerInvokerService>()) {
      Sint.put<AudioPlayerInvokerService>(
        AudioPlayerInvoker(),
        permanent: true,
      );
    }
    return Sint.find<AudioPlayerInvokerService>();
  }

  Future<void> _ensureHivePrepared() {
    if (Sint.isRegistered<AppHiveService>()) return Future<void>.value();
    return _hiveInitFuture ??= Hive.initFlutter().catchError((
      Object error,
      StackTrace stack,
    ) {
      _hiveInitFuture = null;
      // Continue cleanly if Hive is already initialized or unavailable.
    });
  }

  void _attachHandlerStreams(NeomAudioHandler handler) {
    if (identical(_attachedHandler, handler) || _disposed) return;
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _stateSub?.cancel();
    _attachedHandler = handler;

    _posSub = handler.player.positionStream.listen((pos) {
      if (!_disposed) _positionController.add(pos);
    });
    _durSub = handler.player.durationStream.listen((dur) {
      if (!_disposed) _durationController.add(dur);
    });
    _playingSub = handler.player.playingStream.listen((playing) {
      if (!_disposed) _playingController.add(playing);
    });
    _stateSub = handler.player.processingStateStream.listen((state) {
      if (_disposed) return;
      _bufferingController.add(
        state == ProcessingState.loading ||
            state == ProcessingState.buffering,
      );
      if (state == ProcessingState.completed) {
        _completedController.add(null);
      }
    });
  }

  @override
  Future<void> playTrack(
    VrMusicTrack track, {
    required bool Function() isAuthorized,
  }) async {
    if (_disposed) return;
    final uri = Uri.tryParse(track.audioUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      throw StateError('URL de audio inválida para ${track.title}.');
    }

    await _ensureHivePrepared();
    final invoker = _resolveInvoker();
    _activeGrant?.revoke();

    final grantId = ++_grantSequence;
    final playbackId = 'vrlizate:gigmeout:${track.id}:$grantId';
    final grant = EphemeralAudioGrant(
      itemId: playbackId,
      uri: uri,
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 45)),
      isAuthorized: isAuthorized,
    );
    _activeGrant = grant;

    if (invoker is EphemeralAudioService) {
      await (invoker as EphemeralAudioService).beginEphemeralAudio(grant);
    }

    final rawHandler = await invoker.getOrInitAudioHandler();
    if (rawHandler is NeomAudioHandler) {
      _attachHandlerStreams(rawHandler);
    }

    final mediaItem = AppMediaItem(
      id: playbackId,
      name: track.title,
      ownerName: track.artist,
      album: track.album.isNotEmpty ? track.album : 'Gigmeout',
      imgUrl: track.coverUrl,
      url: uri.toString(),
      duration: track.durationSec,
      mediaSource: track.isPublicDomain
          ? AppMediaSource.publicDomain
          : AppMediaSource.external,
      type: MediaItemType.song,
    );

    await invoker.updateNowPlaying(
      items: <AppMediaItem>[mediaItem],
      index: 0,
      recommend: false,
      playItem: true,
      isOffline: false,
    );
  }

  @override
  Future<void> play() async {
    final handler = _attachedHandler;
    if (handler != null) {
      await handler.play();
      return;
    }
    final raw = await _resolveInvoker().getOrInitAudioHandler();
    if (raw is NeomAudioHandler) {
      _attachHandlerStreams(raw);
      await raw.play();
    }
  }

  @override
  Future<void> pause() async {
    final handler = _attachedHandler;
    if (handler != null) {
      await handler.pause();
      return;
    }
    await _resolveInvoker().pauseIfPlaying();
  }

  @override
  Future<void> stop() async {
    _activeGrant?.revoke();
    _activeGrant = null;
    final handler = _attachedHandler;
    if (handler != null) {
      await handler.stop();
      return;
    }
    await _resolveInvoker().stop();
  }

  @override
  Future<void> seek(Duration position) async {
    final handler = _attachedHandler;
    if (handler != null) {
      await handler.seek(position);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeGrant?.revoke();
    _activeGrant = null;
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _stateSub?.cancel();
    _positionController.close();
    _durationController.close();
    _playingController.close();
    _bufferingController.close();
    _completedController.close();
  }
}

/// Persistent Gigmeout VR music deck & freemium timer service.
///
/// Fetches live tracks from Gigmeout's Cloud Function (`getGigmeoutVrCatalog`),
/// plays them continuously across all VRlizate routes via `neom_audio_player`,
/// and enforces Gigmeout's exact freemium listening timer (`300s` guest /
/// `3000s` registered free / unlimited Gig Music & Dominio Público).
class NeomVrGigmeoutDeckService implements VrMusicDeckService {
  NeomVrGigmeoutDeckService({
    VrEcosystemSession? session,
    Uri? catalogUri,
    http.Client? httpClient,
    VrGigmeoutAudioBackend? backend,
    VrGigmeoutTrialQuotaStore? quotaStore,
    VrGigmeoutEntitlement Function()? entitlementResolver,
    DateTime Function()? clock,
    int? guestLimitOverrideSec,
    int? freemiumLimitOverrideSec,
  }) : _ecosystemSession = session,
       _catalogUri = catalogUri ?? _resolveDefaultCatalogUri(),
       _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null,
       _backend = backend ?? NeomAudioPlayerGigmeoutBackend(),
       _ownsBackend = backend == null,
       _quotaStore = quotaStore ?? SharedPrefsGigmeoutQuotaStore(),
       _customEntitlementResolver = entitlementResolver,
       _clock = clock ?? DateTime.now,
       _guestLimitOverrideSec =
           guestLimitOverrideSec ??
           _envPositiveInt('VRLIZATE_GIGMEOUT_GUEST_TRIAL_SECONDS'),
       _freemiumLimitOverrideSec =
           freemiumLimitOverrideSec ??
           _envPositiveInt('VRLIZATE_GIGMEOUT_FREEMIUM_TRIAL_SECONDS') {
    _ecosystemSession?.addListener(_onSessionChanged);
    _attachBackendStreams();
  }

  static const String defaultCatalogUrl =
      'https://us-central1-gig-me-out.cloudfunctions.net/getGigmeoutVrCatalog';
  static const String _catalogCachePrefsKey = 'vrlizate_gigmeout_catalog_cache_v1';

  static Uri _resolveDefaultCatalogUri() {
    const raw = String.fromEnvironment(
      'VRLIZATE_GIGMEOUT_AUDIO_CATALOG_URL',
      defaultValue: defaultCatalogUrl,
    );
    return Uri.tryParse(raw.trim().isEmpty ? defaultCatalogUrl : raw.trim()) ??
        Uri.parse(defaultCatalogUrl);
  }

  static int? _envPositiveInt(String key) {
    final value = switch (key) {
      'VRLIZATE_GIGMEOUT_GUEST_TRIAL_SECONDS' => const int.fromEnvironment(
        'VRLIZATE_GIGMEOUT_GUEST_TRIAL_SECONDS',
        defaultValue: 0,
      ),
      'VRLIZATE_GIGMEOUT_FREEMIUM_TRIAL_SECONDS' => const int.fromEnvironment(
        'VRLIZATE_GIGMEOUT_FREEMIUM_TRIAL_SECONDS',
        defaultValue: 0,
      ),
      _ => 0,
    };
    return value > 0 ? value : null;
  }

  final VrEcosystemSession? _ecosystemSession;
  final Uri _catalogUri;
  final http.Client _http;
  final bool _ownsHttp;
  final VrGigmeoutAudioBackend _backend;
  final bool _ownsBackend;
  final VrGigmeoutTrialQuotaStore _quotaStore;
  final VrGigmeoutEntitlement Function()? _customEntitlementResolver;
  final DateTime Function() _clock;
  final int? _guestLimitOverrideSec;
  final int? _freemiumLimitOverrideSec;

  final _snapshotController =
      StreamController<VrMusicDeckSnapshot>.broadcast();
  final _trialExhaustedController =
      StreamController<VrMusicTrialStatus>.broadcast();

  VrMusicDeckSnapshot _snapshot = const VrMusicDeckSnapshot(
    dailyLimitSeconds: AudioPlayerConstants.guestTrialDuration,
  );
  bool _quotaLoaded = false;
  DateTime? _quotaDayLoaded;
  int _pendingPersistedSeconds = 0;
  DateTime? _catalogFetchedAt;
  bool _autoStartedOnce = false;
  bool _advancingTrack = false;
  bool _disposed = false;

  Timer? _trialTicker;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<void>? _completedSub;
  final math.Random _rng = math.Random();

  @override
  VrMusicDeckSnapshot get currentSnapshot => _snapshot;

  @override
  Stream<VrMusicDeckSnapshot> get snapshotStream => _snapshotController.stream;

  @override
  Stream<VrMusicTrialStatus> get trialExhaustedStream =>
      _trialExhaustedController.stream;

  void _emit(VrMusicDeckSnapshot next) {
    if (_disposed) return;
    _snapshot = next;
    if (!_snapshotController.isClosed) {
      _snapshotController.add(next);
    }
  }

  void _attachBackendStreams() {
    _posSub = _backend.positionStream.listen((pos) {
      if (_disposed) return;
      _emit(_snapshot.copyWith(position: pos));
    });
    _durSub = _backend.durationStream.listen((dur) {
      if (_disposed || dur == null) return;
      _emit(_snapshot.copyWith(duration: dur));
    });
    _playingSub = _backend.playingStream.listen((playing) {
      if (_disposed) return;
      if (playing != _snapshot.isPlaying) {
        _emit(_snapshot.copyWith(isPlaying: playing));
      }
      if (playing) {
        _ensureTrialTickerRunning();
      } else {
        _stopTrialTicker(flush: true);
      }
    });
    _bufferingSub = _backend.bufferingStream.listen((buffering) {
      if (_disposed || buffering == _snapshot.isBuffering) return;
      _emit(_snapshot.copyWith(isBuffering: buffering));
    });
    _completedSub = _backend.completedStream.listen((_) {
      if (_disposed || _advancingTrack) return;
      unawaited(_handleTrackCompleted());
    });
  }

  void _onSessionChanged() {
    if (_disposed) return;
    unawaited(refreshEntitlement());
  }

  VrGigmeoutEntitlement _resolveEntitlement() {
    if (_customEntitlementResolver != null) return _customEntitlementResolver();
    final session = _ecosystemSession;
    if (session == null || !session.isAuthenticated) {
      return const VrGigmeoutEntitlement(
        isAuthenticated: false,
        hasUnlimitedSubscription: false,
      );
    }
    var unlimited = false;
    try {
      final users = session.userService;
      if (users != null) {
        final u = users.user;
        unlimited =
            users.subscriptionLevel.value > SubscriptionLevel.freemium.value ||
            u.subscriptionId.isNotEmpty ||
            u.userRole.value > UserRole.subscriber.value;
      }
    } catch (_) {
      unlimited = false;
    }
    return VrGigmeoutEntitlement(
      isAuthenticated: true,
      hasUnlimitedSubscription: unlimited,
    );
  }

  VrMusicFreemiumPolicy _effectivePolicy(VrMusicFreemiumPolicy raw) {
    return VrMusicFreemiumPolicy(
      guestDailyLimitSec: _guestLimitOverrideSec ?? raw.guestDailyLimitSec,
      freemiumDailyLimitSec:
          _freemiumLimitOverrideSec ?? raw.freemiumDailyLimitSec,
      tickSeconds: raw.tickSeconds,
      upgradeUrl: raw.upgradeUrl,
      subscriptionName: raw.subscriptionName,
      subscriptionPriceMxn: raw.subscriptionPriceMxn,
    );
  }

  Future<void> _ensureDailyQuotaLoaded() async {
    final now = _clock();
    final sameDay =
        _quotaLoaded &&
        _quotaDayLoaded != null &&
        _quotaDayLoaded!.year == now.year &&
        _quotaDayLoaded!.month == now.month &&
        _quotaDayLoaded!.day == now.day;
    if (sameDay) return;

    final used = await _quotaStore.loadDailyUsedSeconds(now);
    _quotaLoaded = true;
    _quotaDayLoaded = now;
    _pendingPersistedSeconds = 0;
    _applyEntitlementToSnapshot(dailyUsedSeconds: used);
  }

  ({VrMusicTrialStatus status, int limitSec}) _evaluateTrialState({
    required VrMusicTrack? track,
    required int usedSeconds,
    required VrMusicFreemiumPolicy policy,
  }) {
    final entitlement = _resolveEntitlement();
    final effective = _effectivePolicy(policy);
    final limit = entitlement.isAuthenticated
        ? effective.freemiumDailyLimitSec
        : effective.guestDailyLimitSec;

    if (entitlement.hasUnlimitedSubscription ||
        (track?.isPublicDomain ?? false)) {
      return (status: VrMusicTrialStatus.unlimited, limitSec: limit);
    }

    if (usedSeconds >= limit) {
      return (
        status: entitlement.isAuthenticated
            ? VrMusicTrialStatus.freemiumExhausted
            : VrMusicTrialStatus.guestExhausted,
        limitSec: limit,
      );
    }

    return (
      status: entitlement.isAuthenticated
          ? VrMusicTrialStatus.freemiumActive
          : VrMusicTrialStatus.guestActive,
      limitSec: limit,
    );
  }

  void _applyEntitlementToSnapshot({
    int? dailyUsedSeconds,
    VrMusicFreemiumPolicy? policy,
    VrMusicTrack? overrideTrack,
  }) {
    final effectivePolicy = _effectivePolicy(policy ?? _snapshot.policy);
    final used = dailyUsedSeconds ?? _snapshot.dailyUsedSeconds;
    final eval = _evaluateTrialState(
      track: overrideTrack ?? _snapshot.currentTrack,
      usedSeconds: used,
      policy: effectivePolicy,
    );
    _emit(
      _snapshot.copyWith(
        policy: effectivePolicy,
        dailyUsedSeconds: used,
        dailyLimitSeconds: eval.limitSec,
        trialStatus: eval.status,
      ),
    );
  }

  bool _isTrackCurrentlyAuthorized(VrMusicTrack track) {
    if (_disposed) return false;
    final eval = _evaluateTrialState(
      track: track,
      usedSeconds: _snapshot.dailyUsedSeconds,
      policy: _snapshot.policy,
    );
    return eval.status != VrMusicTrialStatus.guestExhausted &&
        eval.status != VrMusicTrialStatus.freemiumExhausted;
  }

  void _ensureTrialTickerRunning() {
    if (_disposed || _trialTicker?.isActive == true) return;
    _trialTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_onTrialTick());
    });
  }

  void _stopTrialTicker({bool flush = false}) {
    _trialTicker?.cancel();
    _trialTicker = null;
    if (flush && _pendingPersistedSeconds > 0) {
      final delta = _pendingPersistedSeconds;
      _pendingPersistedSeconds = 0;
      unawaited(
        _quotaStore.saveDailyUsedSeconds(
          _clock(),
          _snapshot.dailyUsedSeconds,
          deltaSeconds: delta,
        ),
      );
    }
  }

  Future<void> _onTrialTick() async {
    if (_disposed || !_snapshot.isPlaying) {
      _stopTrialTicker(flush: true);
      return;
    }

    // Handle midnight rollover seamlessly while listening across days.
    final now = _clock();
    if (_quotaDayLoaded != null &&
        (_quotaDayLoaded!.day != now.day ||
            _quotaDayLoaded!.month != now.month ||
            _quotaDayLoaded!.year != now.year)) {
      _quotaDayLoaded = now;
      _pendingPersistedSeconds = 0;
      await _quotaStore.saveDailyUsedSeconds(now, 0);
      _applyEntitlementToSnapshot(dailyUsedSeconds: 0);
    }

    final track = _snapshot.currentTrack;
    final evalBefore = _evaluateTrialState(
      track: track,
      usedSeconds: _snapshot.dailyUsedSeconds,
      policy: _snapshot.policy,
    );
    if (evalBefore.status == VrMusicTrialStatus.unlimited) {
      if (_snapshot.trialStatus != VrMusicTrialStatus.unlimited) {
        _applyEntitlementToSnapshot();
      }
      return;
    }

    final nextUsed = _snapshot.dailyUsedSeconds + 1;
    _pendingPersistedSeconds += 1;

    final evalAfter = _evaluateTrialState(
      track: track,
      usedSeconds: nextUsed,
      policy: _snapshot.policy,
    );

    _emit(
      _snapshot.copyWith(
        dailyUsedSeconds: nextUsed,
        dailyLimitSeconds: evalAfter.limitSec,
        trialStatus: evalAfter.status,
      ),
    );

    final tickInterval = math.max(
      1,
      _snapshot.policy.tickSeconds,
    );
    if (_pendingPersistedSeconds >= tickInterval ||
        evalAfter.status == VrMusicTrialStatus.guestExhausted ||
        evalAfter.status == VrMusicTrialStatus.freemiumExhausted) {
      final delta = _pendingPersistedSeconds;
      _pendingPersistedSeconds = 0;
      await _quotaStore.saveDailyUsedSeconds(
        now,
        nextUsed,
        deltaSeconds: delta,
      );
    }

    if (evalAfter.status == VrMusicTrialStatus.guestExhausted ||
        evalAfter.status == VrMusicTrialStatus.freemiumExhausted) {
      await _enforceTrialExhausted(evalAfter.status);
    }
  }

  Future<void> _enforceTrialExhausted(VrMusicTrialStatus reason) async {
    _stopTrialTicker(flush: true);
    try {
      await _backend.pause();
    } catch (_) {}
    _emit(
      _snapshot.copyWith(
        isPlaying: false,
        isBuffering: false,
        trialStatus: reason,
      ),
    );
    if (!_disposed && !_trialExhaustedController.isClosed) {
      _trialExhaustedController.add(reason);
    }
  }

  Future<void> _handleTrackCompleted() async {
    _advancingTrack = true;
    try {
      if (!_snapshot.hasTracks) return;
      if (!_snapshot.repeatAll &&
          !_snapshot.shuffle &&
          _snapshot.currentIndex >= _snapshot.tracks.length - 1) {
        _emit(
          _snapshot.copyWith(
            isPlaying: false,
            position: Duration.zero,
          ),
        );
        return;
      }
      await next();
    } finally {
      _advancingTrack = false;
    }
  }

  @override
  Future<void> refreshEntitlement() async {
    if (_disposed) return;
    await _ensureDailyQuotaLoaded();
    _applyEntitlementToSnapshot();
    if (_snapshot.isPlaying && _snapshot.isTrialExhausted) {
      await _enforceTrialExhausted(_snapshot.trialStatus);
    }
  }

  @override
  Future<List<VrMusicTrack>> loadCatalog({
    bool forceRefresh = false,
    String? query,
    String? genre,
  }) async {
    if (_disposed) return _snapshot.tracks;
    await _ensureDailyQuotaLoaded();

    final hasFilters =
        (query != null && query.trim().isNotEmpty) ||
        (genre != null && genre.trim().isNotEmpty);

    if (!forceRefresh &&
        !hasFilters &&
        _snapshot.tracks.isNotEmpty &&
        _catalogFetchedAt != null &&
        _clock().difference(_catalogFetchedAt!) < const Duration(minutes: 5)) {
      return _snapshot.tracks;
    }

    _emit(_snapshot.copyWith(isLoadingCatalog: true, clearError: true));

    try {
      final params = <String, String>{};
      if (query != null && query.trim().isNotEmpty) {
        params['q'] = query.trim();
      }
      if (genre != null && genre.trim().isNotEmpty) {
        params['genre'] = genre.trim();
      }
      final targetUri = params.isEmpty
          ? _catalogUri
          : _catalogUri.replace(
              queryParameters: {..._catalogUri.queryParameters, ...params},
            );

      final response = await _http
          .get(targetUri, headers: const {'accept': 'application/json'})
          .timeout(const Duration(seconds: 12));

      if (response.statusCode != 200) {
        throw StateError('HTTP ${response.statusCode}');
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid Gigmeout catalog envelope.');
      }

      final parsed = _parseCatalogPayload(decoded);
      if (!hasFilters && parsed.tracks.isNotEmpty) {
        _catalogFetchedAt = _clock();
        unawaited(_writeCatalogCache(response.body));
      }

      final nextIndex = _resolvePreservedIndex(parsed.tracks);
      final effectivePolicy = _effectivePolicy(parsed.policy);
      final currentTrack =
          nextIndex >= 0 && nextIndex < parsed.tracks.length
              ? parsed.tracks[nextIndex]
              : null;
      final eval = _evaluateTrialState(
        track: currentTrack,
        usedSeconds: _snapshot.dailyUsedSeconds,
        policy: effectivePolicy,
      );

      _emit(
        _snapshot.copyWith(
          tracks: parsed.tracks,
          availableGenres: parsed.genres,
          currentIndex: nextIndex,
          isLoadingCatalog: false,
          policy: effectivePolicy,
          dailyLimitSeconds: eval.limitSec,
          trialStatus: eval.status,
          clearError: true,
          catalogSourceLabel: 'Gigmeout Cloud',
        ),
      );
      return parsed.tracks;
    } catch (error) {
      // Fall back cleanly to the last persisted Cloud Function snapshot when
      // offline so users still see Gigmeout's catalog metadata.
      if (!hasFilters && _snapshot.tracks.isEmpty) {
        final cached = await _readCatalogCache();
        if (cached != null && cached.tracks.isNotEmpty) {
          final effectivePolicy = _effectivePolicy(cached.policy);
          final eval = _evaluateTrialState(
            track: cached.tracks.first,
            usedSeconds: _snapshot.dailyUsedSeconds,
            policy: effectivePolicy,
          );
          _emit(
            _snapshot.copyWith(
              tracks: cached.tracks,
              availableGenres: cached.genres,
              currentIndex: 0,
              isLoadingCatalog: false,
              policy: effectivePolicy,
              dailyLimitSeconds: eval.limitSec,
              trialStatus: eval.status,
              catalogSourceLabel: 'Gigmeout (caché)',
            ),
          );
          return cached.tracks;
        }
      }
      _emit(
        _snapshot.copyWith(
          isLoadingCatalog: false,
          errorMessage:
              'No se pudo cargar el catálogo de Gigmeout en este momento.',
        ),
      );
      return _snapshot.tracks;
    }
  }

  ({
    List<VrMusicTrack> tracks,
    List<String> genres,
    VrMusicFreemiumPolicy policy,
  })
  _parseCatalogPayload(Map<String, dynamic> decoded) {
    final rawPolicy = decoded['policy'];
    final policy = rawPolicy is Map
        ? VrMusicFreemiumPolicy.fromJson(
            rawPolicy.map((k, v) => MapEntry(k.toString(), v)),
          )
        : VrMusicFreemiumPolicy.gigmeoutDefault;

    final rawItems = decoded['items'];
    final tracks = <VrMusicTrack>[];
    if (rawItems is List) {
      for (final entry in rawItems) {
        if (entry is! Map) continue;
        final mapped = entry.map((k, v) => MapEntry(k.toString(), v));
        final track = VrMusicTrack.fromJson(mapped);
        if (track.id.isNotEmpty &&
            track.title.isNotEmpty &&
            track.audioUrl.startsWith('https://')) {
          tracks.add(track);
        }
      }
    }

    final rawGenres = decoded['genres'];
    final genres = rawGenres is List
        ? List<String>.unmodifiable(
            rawGenres
                .map((e) => e?.toString().trim() ?? '')
                .where((e) => e.isNotEmpty),
          )
        : List<String>.unmodifiable(
            {for (final t in tracks) ...t.genres}.toList()..sort(),
          );

    return (
      tracks: List<VrMusicTrack>.unmodifiable(tracks),
      genres: genres,
      policy: policy,
    );
  }

  int _resolvePreservedIndex(List<VrMusicTrack> newTracks) {
    if (newTracks.isEmpty) return -1;
    final currentId = _snapshot.currentTrack?.id;
    if (currentId != null && currentId.isNotEmpty) {
      final found = newTracks.indexWhere((t) => t.id == currentId);
      if (found >= 0) return found;
    }
    return _snapshot.currentIndex >= 0 &&
            _snapshot.currentIndex < newTracks.length
        ? _snapshot.currentIndex
        : 0;
  }

  Future<void> _writeCatalogCache(String rawJson) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_catalogCachePrefsKey, rawJson);
    } catch (_) {}
  }

  Future<
    ({
      List<VrMusicTrack> tracks,
      List<String> genres,
      VrMusicFreemiumPolicy policy,
    })?
  >
  _readCatalogCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_catalogCachePrefsKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return _parseCatalogPayload(decoded);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> ensureContinuousPlayback() async {
    if (_disposed) return false;
    await _ensureDailyQuotaLoaded();
    if (_snapshot.isPlaying) return true;
    if (_autoStartedOnce) return false;

    final tracks = _snapshot.hasTracks
        ? _snapshot.tracks
        : await loadCatalog();
    if (tracks.isEmpty) return false;
    _autoStartedOnce = true;

    final startIndex = _snapshot.currentIndex >= 0 &&
            _snapshot.currentIndex < tracks.length
        ? _snapshot.currentIndex
        : 0;
    return playTrackAt(startIndex);
  }

  @override
  Future<bool> playTrackAt(int index, {List<VrMusicTrack>? queue}) async {
    if (_disposed) return false;
    await _ensureDailyQuotaLoaded();

    final tracks = queue != null
        ? List<VrMusicTrack>.unmodifiable(queue)
        : _snapshot.tracks;
    if (tracks.isEmpty) return false;

    final safeIndex = index.clamp(0, tracks.length - 1);
    final track = tracks[safeIndex];
    final eval = _evaluateTrialState(
      track: track,
      usedSeconds: _snapshot.dailyUsedSeconds,
      policy: _snapshot.policy,
    );

    if (eval.status == VrMusicTrialStatus.guestExhausted ||
        eval.status == VrMusicTrialStatus.freemiumExhausted) {
      _emit(
        _snapshot.copyWith(
          tracks: tracks,
          currentIndex: safeIndex,
          isPlaying: false,
          isBuffering: false,
          dailyLimitSeconds: eval.limitSec,
          trialStatus: eval.status,
        ),
      );
      await _enforceTrialExhausted(eval.status);
      return false;
    }

    _emit(
      _snapshot.copyWith(
        tracks: tracks,
        currentIndex: safeIndex,
        isBuffering: true,
        isMiniPlayerVisible: true,
        position: Duration.zero,
        duration: track.duration,
        dailyLimitSeconds: eval.limitSec,
        trialStatus: eval.status,
        clearError: true,
      ),
    );

    try {
      await _backend.playTrack(
        track,
        isAuthorized: () => _isTrackCurrentlyAuthorized(track),
      );
      _emit(
        _snapshot.copyWith(
          isPlaying: true,
          isBuffering: false,
          clearError: true,
        ),
      );
      _ensureTrialTickerRunning();
      return true;
    } catch (error) {
      _stopTrialTicker(flush: true);
      _emit(
        _snapshot.copyWith(
          isPlaying: false,
          isBuffering: false,
          errorMessage: 'No se pudo reproducir «${track.title}».',
        ),
      );
      return false;
    }
  }

  @override
  Future<bool> playTrackById(String trackId) async {
    if (!_snapshot.hasTracks) {
      await loadCatalog();
    }
    final index = _snapshot.tracks.indexWhere((t) => t.id == trackId);
    if (index < 0) return false;
    return playTrackAt(index);
  }

  @override
  Future<bool> togglePlayPause() async {
    if (_snapshot.isPlaying) {
      await pause();
      return false;
    }
    return play();
  }

  @override
  Future<bool> play() async {
    if (_disposed) return false;
    await _ensureDailyQuotaLoaded();

    if (!_snapshot.hasTracks) {
      await loadCatalog();
      if (!_snapshot.hasTracks) return false;
    }
    if (_snapshot.currentTrack == null) {
      return playTrackAt(0);
    }

    final track = _snapshot.currentTrack!;
    final eval = _evaluateTrialState(
      track: track,
      usedSeconds: _snapshot.dailyUsedSeconds,
      policy: _snapshot.policy,
    );
    if (eval.status == VrMusicTrialStatus.guestExhausted ||
        eval.status == VrMusicTrialStatus.freemiumExhausted) {
      await _enforceTrialExhausted(eval.status);
      return false;
    }

    if (_snapshot.position == Duration.zero) {
      return playTrackAt(_snapshot.currentIndex);
    }

    try {
      await _backend.play();
      _emit(
        _snapshot.copyWith(
          isPlaying: true,
          isBuffering: false,
          dailyLimitSeconds: eval.limitSec,
          trialStatus: eval.status,
          clearError: true,
        ),
      );
      _ensureTrialTickerRunning();
      return true;
    } catch (_) {
      return playTrackAt(_snapshot.currentIndex);
    }
  }

  @override
  Future<void> pause() async {
    _stopTrialTicker(flush: true);
    try {
      await _backend.pause();
    } catch (_) {}
    _emit(_snapshot.copyWith(isPlaying: false, isBuffering: false));
  }

  @override
  Future<void> stop() async {
    _stopTrialTicker(flush: true);
    try {
      await _backend.stop();
    } catch (_) {}
    _emit(
      _snapshot.copyWith(
        isPlaying: false,
        isBuffering: false,
        position: Duration.zero,
      ),
    );
  }

  @override
  Future<bool> next() async {
    if (!_snapshot.hasTracks) {
      await loadCatalog();
      if (!_snapshot.hasTracks) return false;
    }
    final count = _snapshot.tracks.length;
    if (count == 0) return false;

    int nextIdx;
    if (_snapshot.shuffle && count > 1) {
      do {
        nextIdx = _rng.nextInt(count);
      } while (nextIdx == _snapshot.currentIndex);
    } else {
      nextIdx = (_snapshot.currentIndex + 1) % count;
    }
    return playTrackAt(nextIdx);
  }

  @override
  Future<bool> previous() async {
    if (!_snapshot.hasTracks) return false;
    if (_snapshot.position.inSeconds > 4) {
      await seek(Duration.zero);
      return _snapshot.isPlaying;
    }
    final count = _snapshot.tracks.length;
    final prevIdx = (_snapshot.currentIndex - 1 + count) % count;
    return playTrackAt(prevIdx);
  }

  @override
  Future<void> seek(Duration position) async {
    final safePos = position.isNegative ? Duration.zero : position;
    try {
      await _backend.seek(safePos);
      _emit(_snapshot.copyWith(position: safePos));
    } catch (_) {}
  }

  @override
  void toggleShuffle() {
    _emit(_snapshot.copyWith(shuffle: !_snapshot.shuffle));
  }

  @override
  void toggleRepeatAll() {
    _emit(_snapshot.copyWith(repeatAll: !_snapshot.repeatAll));
  }

  @override
  void setMiniPlayerVisible(bool visible) {
    if (_snapshot.isMiniPlayerVisible == visible) return;
    _emit(_snapshot.copyWith(isMiniPlayerVisible: visible));
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stopTrialTicker(flush: true);
    _ecosystemSession?.removeListener(_onSessionChanged);
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _bufferingSub?.cancel();
    _completedSub?.cancel();
    if (_ownsBackend) _backend.dispose();
    if (_ownsHttp) _http.close();
    _snapshotController.close();
    _trialExhaustedController.close();
  }
}
