import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:neom_books/data/nupale_trial_usage_manager.dart';
import 'package:neom_core/domain/use_cases/app_hive_service.dart';
import 'package:neom_core/utils/enums/subscription_level.dart';
import 'package:neom_core/utils/enums/user_role.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sint/sint.dart';
import 'package:vrlizate_core/vrlizate_core.dart';

import '../auth/vr_ecosystem_session.dart';

/// Persistence seam for EMXI's daily NUPALE free reading seconds.
abstract interface class VrEmxiNupaleQuotaStore {
  Future<int> loadDailyReadSeconds(DateTime now);
  Future<void> saveDailyReadSeconds(
    DateTime now,
    int totalSeconds, {
    int deltaSeconds = 0,
  });
}

/// Default NUPALE daily reading quota store persisted in `SharedPreferences`
/// with best-effort sync to `neom_books`'s [NupaleTrialUsageManager] (Hive).
class SharedPrefsEmxiNupaleQuotaStore implements VrEmxiNupaleQuotaStore {
  static const String _dayKey = 'vrlizate_emxi_nupale_daily_day_v1';
  static const String _usedKey = 'vrlizate_emxi_nupale_daily_used_sec_v1';

  static String _formatDay(DateTime dt) =>
      '${dt.year.toString().padLeft(4, '0')}-'
      '${dt.month.toString().padLeft(2, '0')}-'
      '${dt.day.toString().padLeft(2, '0')}';

  @override
  Future<int> loadDailyReadSeconds(DateTime now) async {
    final today = _formatDay(now);
    int prefsUsage = 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_dayKey) == today) {
        prefsUsage = (prefs.getInt(_usedKey) ?? 0).clamp(0, 86400);
      } else {
        await prefs.setString(_dayKey, today);
        await prefs.setInt(_usedKey, 0);
      }
    } catch (_) {}

    int hiveUsage = 0;
    if (Sint.isRegistered<AppHiveService>()) {
      try {
        hiveUsage = (await NupaleTrialUsageManager().getDailyTrialUsage())
            .clamp(0, 86400);
      } catch (_) {}
    }
    return math.max(prefsUsage, hiveUsage);
  }

  @override
  Future<void> saveDailyReadSeconds(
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
    } catch (_) {}
    if (deltaSeconds > 0 && Sint.isRegistered<AppHiveService>()) {
      try {
        await NupaleTrialUsageManager().increaseDailyTrialUsage(deltaSeconds);
      } catch (_) {}
    }
  }
}

/// Open Neom VR portal service for EMXI (`emxi-9c5b5`):
/// - Fetches live digital books (PDF), literary social feed posts, and events
///   from EMXI's `getEmxiVrPortal` Cloud Function.
/// - Enforces EMXI's official NUPALE freemium reading timer (`600s/day` +
///   `40%` / max 40 pages sample) with automatic daily reset and instant unlock
///   for EMXI Lecturas subscribers and public-domain works.
class NeomVrEmxiPortalService implements VrEmxiPortalService {
  NeomVrEmxiPortalService({
    VrEcosystemSession? session,
    Uri? portalUri,
    http.Client? httpClient,
    VrEmxiNupaleQuotaStore? quotaStore,
    bool Function()? unlimitedEntitlementResolver,
    DateTime Function()? clock,
    int? dailyFreeSecondsOverride,
  }) : _ecosystemSession = session,
       _portalUri = portalUri ?? _resolveDefaultPortalUri(),
       _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null,
       _quotaStore = quotaStore ?? SharedPrefsEmxiNupaleQuotaStore(),
       _customUnlimitedResolver = unlimitedEntitlementResolver,
       _clock = clock ?? DateTime.now,
       _dailyFreeSecondsOverride =
           dailyFreeSecondsOverride ?? _envDailySecondsOverride() {
    _ecosystemSession?.addListener(_onSessionChanged);
  }

  static const String defaultPortalUrl =
      'https://us-central1-emxi-9c5b5.cloudfunctions.net/getEmxiVrPortal';
  static const String _portalCachePrefsKey = 'vrlizate_emxi_portal_cache_v1';

  static Uri _resolveDefaultPortalUri() {
    const raw = String.fromEnvironment(
      'VRLIZATE_EMXI_PORTAL_URL',
      defaultValue: defaultPortalUrl,
    );
    return Uri.tryParse(raw.trim().isEmpty ? defaultPortalUrl : raw.trim()) ??
        Uri.parse(defaultPortalUrl);
  }

  static int? _envDailySecondsOverride() {
    const value = int.fromEnvironment(
      'VRLIZATE_EMXI_DAILY_TRIAL_SECONDS',
      defaultValue: 0,
    );
    return value > 0 ? value : null;
  }

  final VrEcosystemSession? _ecosystemSession;
  final Uri _portalUri;
  final http.Client _http;
  final bool _ownsHttp;
  final VrEmxiNupaleQuotaStore _quotaStore;
  final bool Function()? _customUnlimitedResolver;
  final DateTime Function() _clock;
  final int? _dailyFreeSecondsOverride;

  final _snapshotController =
      StreamController<VrEmxiPortalSnapshot>.broadcast();

  VrEmxiPortalSnapshot _snapshot = const VrEmxiPortalSnapshot();
  bool _quotaLoaded = false;
  DateTime? _quotaDayLoaded;
  DateTime? _lastFetchedAt;
  bool _disposed = false;

  @override
  VrEmxiPortalSnapshot get currentSnapshot => _snapshot;

  @override
  Stream<VrEmxiPortalSnapshot> get snapshotStream => _snapshotController.stream;

  void _emit(VrEmxiPortalSnapshot next) {
    if (_disposed) return;
    _snapshot = next;
    if (!_snapshotController.isClosed) {
      _snapshotController.add(next);
    }
  }

  void _onSessionChanged() {
    if (_disposed) return;
    unawaited(refreshEntitlement());
  }

  bool _resolveUnlimited() {
    if (_customUnlimitedResolver != null) return _customUnlimitedResolver();
    final session = _ecosystemSession;
    if (session == null || !session.isAuthenticated) return false;
    try {
      final users = session.userService;
      if (users == null) return false;
      final u = users.user;
      return users.subscriptionLevel.value > SubscriptionLevel.freemium.value ||
          u.subscriptionId.isNotEmpty ||
          u.userRole.value > UserRole.subscriber.value;
    } catch (_) {
      return false;
    }
  }

  VrEmxiNupalePolicy _effectivePolicy(VrEmxiNupalePolicy raw) {
    if (_dailyFreeSecondsOverride == null) return raw;
    return VrEmxiNupalePolicy(
      dailyFreeSeconds: _dailyFreeSecondsOverride,
      sampleMaxPages: raw.sampleMaxPages,
      samplePercentage: raw.samplePercentage,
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

    final used = await _quotaStore.loadDailyReadSeconds(now);
    _quotaLoaded = true;
    _quotaDayLoaded = now;
    _applyEntitlement(dailyReadSeconds: used);
  }

  void _applyEntitlement({
    int? dailyReadSeconds,
    VrEmxiNupalePolicy? policy,
  }) {
    final effective = _effectivePolicy(policy ?? _snapshot.policy);
    final used = dailyReadSeconds ?? _snapshot.dailyReadSeconds;
    final unlimited = _resolveUnlimited();
    final status = unlimited
        ? VrEmxiReadingTrialStatus.unlimited
        : (used >= effective.dailyFreeSeconds
              ? VrEmxiReadingTrialStatus.timeExhausted
              : VrEmxiReadingTrialStatus.active);

    _emit(
      _snapshot.copyWith(
        policy: effective,
        dailyReadSeconds: used,
        isUnlimited: unlimited,
        trialStatus: status,
      ),
    );
  }

  @override
  int allowedMaxPagesForBook(VrEmxiBook book, {required int totalPages}) {
    if (totalPages <= 0) return 0;
    if (_resolveUnlimited() || book.isPublicDomain) return totalPages;
    return _snapshot.policy.samplePageLimitFor(totalPages);
  }

  @override
  Future<VrEmxiReadingTrialStatus> recordReadingSeconds(
    int seconds, {
    required VrEmxiBook book,
  }) async {
    if (_disposed) return _snapshot.trialStatus;
    await _ensureDailyQuotaLoaded();

    final unlimited = _resolveUnlimited() || book.isPublicDomain;
    if (unlimited) {
      if (!_snapshot.isUnlimited && _resolveUnlimited()) {
        _applyEntitlement();
      }
      return VrEmxiReadingTrialStatus.unlimited;
    }

    final now = _clock();
    var currentUsed = _snapshot.dailyReadSeconds;
    if (_quotaDayLoaded != null &&
        (_quotaDayLoaded!.day != now.day ||
            _quotaDayLoaded!.month != now.month ||
            _quotaDayLoaded!.year != now.year)) {
      _quotaDayLoaded = now;
      currentUsed = 0;
    }

    final delta = seconds < 0 ? 0 : seconds;
    final nextUsed = (currentUsed + delta).clamp(0, 86400);
    if (delta > 0) {
      await _quotaStore.saveDailyReadSeconds(
        now,
        nextUsed,
        deltaSeconds: delta,
      );
    }

    final exhausted = nextUsed >= _snapshot.policy.dailyFreeSeconds;
    final status = exhausted
        ? VrEmxiReadingTrialStatus.timeExhausted
        : VrEmxiReadingTrialStatus.active;
    _emit(
      _snapshot.copyWith(
        dailyReadSeconds: nextUsed,
        isUnlimited: false,
        trialStatus: status,
      ),
    );
    return status;
  }

  @override
  Future<void> refreshEntitlement() async {
    if (_disposed) return;
    await _ensureDailyQuotaLoaded();
    _applyEntitlement();
  }

  @override
  Future<VrEmxiPortalSnapshot> loadPortal({
    bool forceRefresh = false,
    String? query,
    String? genre,
  }) async {
    if (_disposed) return _snapshot;
    await _ensureDailyQuotaLoaded();

    final hasFilters =
        (query != null && query.trim().isNotEmpty) ||
        (genre != null && genre.trim().isNotEmpty);

    if (!forceRefresh &&
        !hasFilters &&
        (_snapshot.books.isNotEmpty || _snapshot.posts.isNotEmpty) &&
        _lastFetchedAt != null &&
        _clock().difference(_lastFetchedAt!) < const Duration(minutes: 5)) {
      return _snapshot;
    }

    _emit(_snapshot.copyWith(isLoading: true, clearError: true));

    try {
      final params = <String, String>{};
      if (query != null && query.trim().isNotEmpty) params['q'] = query.trim();
      if (genre != null && genre.trim().isNotEmpty) {
        params['genre'] = genre.trim();
      }
      final uri = params.isEmpty
          ? _portalUri
          : _portalUri.replace(
              queryParameters: {..._portalUri.queryParameters, ...params},
            );

      final resp = await _http
          .get(uri, headers: const {'accept': 'application/json'})
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        throw StateError('HTTP ${resp.statusCode}');
      }

      final decoded = jsonDecode(resp.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid EMXI VR portal response.');
      }

      final parsed = _parsePortalPayload(decoded);
      if (!hasFilters &&
          (parsed.books.isNotEmpty || parsed.posts.isNotEmpty)) {
        _lastFetchedAt = _clock();
        unawaited(_writeCache(resp.body));
      }

      final effectivePolicy = _effectivePolicy(parsed.policy);
      final unlimited = _resolveUnlimited();
      final status = unlimited
          ? VrEmxiReadingTrialStatus.unlimited
          : (_snapshot.dailyReadSeconds >= effectivePolicy.dailyFreeSeconds
                ? VrEmxiReadingTrialStatus.timeExhausted
                : VrEmxiReadingTrialStatus.active);

      _emit(
        _snapshot.copyWith(
          books: parsed.books,
          posts: parsed.posts,
          events: parsed.events,
          availableGenres: parsed.genres,
          isLoading: false,
          policy: effectivePolicy,
          isUnlimited: unlimited,
          trialStatus: status,
          clearError: true,
          sourceLabel: 'EMXI Cloud',
        ),
      );
      return _snapshot;
    } catch (_) {
      if (!hasFilters && _snapshot.books.isEmpty && _snapshot.posts.isEmpty) {
        final cached = await _readCache();
        if (cached != null) {
          final effectivePolicy = _effectivePolicy(cached.policy);
          final unlimited = _resolveUnlimited();
          _emit(
            _snapshot.copyWith(
              books: cached.books,
              posts: cached.posts,
              events: cached.events,
              availableGenres: cached.genres,
              isLoading: false,
              policy: effectivePolicy,
              isUnlimited: unlimited,
              trialStatus: unlimited
                  ? VrEmxiReadingTrialStatus.unlimited
                  : (_snapshot.dailyReadSeconds >=
                            effectivePolicy.dailyFreeSeconds
                        ? VrEmxiReadingTrialStatus.timeExhausted
                        : VrEmxiReadingTrialStatus.active),
              sourceLabel: 'EMXI (caché)',
            ),
          );
          return _snapshot;
        }
      }
      _emit(
        _snapshot.copyWith(
          isLoading: false,
          errorMessage: 'No se pudo cargar el portal de EMXI en este momento.',
        ),
      );
      return _snapshot;
    }
  }

  ({
    List<VrEmxiBook> books,
    List<VrEmxiSocialPost> posts,
    List<VrEmxiEvent> events,
    List<String> genres,
    VrEmxiNupalePolicy policy,
  })
  _parsePortalPayload(Map<String, dynamic> decoded) {
    final rawPolicy = decoded['policy'];
    final policy = rawPolicy is Map
        ? VrEmxiNupalePolicy.fromJson(
            rawPolicy.map((k, v) => MapEntry(k.toString(), v)),
          )
        : VrEmxiNupalePolicy.emxiDefault;

    final books = <VrEmxiBook>[];
    if (decoded['books'] is List) {
      for (final entry in decoded['books'] as List) {
        if (entry is! Map) continue;
        final book = VrEmxiBook.fromJson(
          entry.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (book.id.isNotEmpty &&
            book.title.isNotEmpty &&
            book.pdfUrl.startsWith('https://')) {
          books.add(book);
        }
      }
    }

    final posts = <VrEmxiSocialPost>[];
    if (decoded['posts'] is List) {
      for (final entry in decoded['posts'] as List) {
        if (entry is! Map) continue;
        final post = VrEmxiSocialPost.fromJson(
          entry.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (post.id.isNotEmpty &&
            (post.caption.isNotEmpty || post.mediaUrl.isNotEmpty)) {
          posts.add(post);
        }
      }
    }

    final events = <VrEmxiEvent>[];
    if (decoded['events'] is List) {
      for (final entry in decoded['events'] as List) {
        if (entry is! Map) continue;
        final ev = VrEmxiEvent.fromJson(
          entry.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (ev.id.isNotEmpty && ev.title.isNotEmpty) {
          events.add(ev);
        }
      }
    }

    final genres = decoded['genres'] is List
        ? List<String>.unmodifiable(
            (decoded['genres'] as List)
                .map((e) => e?.toString().trim() ?? '')
                .where((e) => e.isNotEmpty),
          )
        : List<String>.unmodifiable(
            {for (final b in books) ...b.genres}.toList()..sort(),
          );

    return (
      books: List<VrEmxiBook>.unmodifiable(books),
      posts: List<VrEmxiSocialPost>.unmodifiable(posts),
      events: List<VrEmxiEvent>.unmodifiable(events),
      genres: genres,
      policy: policy,
    );
  }

  Future<void> _writeCache(String rawJson) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_portalCachePrefsKey, rawJson);
    } catch (_) {}
  }

  Future<
    ({
      List<VrEmxiBook> books,
      List<VrEmxiSocialPost> posts,
      List<VrEmxiEvent> events,
      List<String> genres,
      VrEmxiNupalePolicy policy,
    })?
  >
  _readCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_portalCachePrefsKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return _parsePortalPayload(decoded);
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _ecosystemSession?.removeListener(_onSessionChanged);
    if (_ownsHttp) _http.close();
    _snapshotController.close();
  }
}
