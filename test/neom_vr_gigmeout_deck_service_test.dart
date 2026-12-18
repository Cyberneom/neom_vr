import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neom_vr/neom_vr_ecosystem.dart';
import 'package:vrlizate_core/vrlizate_core.dart';

class _FakeQuotaStore implements VrGigmeoutTrialQuotaStore {
  _FakeQuotaStore();

  int usedSeconds = 0;
  int saveCalls = 0;
  String? lastDay;

  static String _dayKey(DateTime dt) => '${dt.year}-${dt.month}-${dt.day}';

  @override
  Future<int> loadDailyUsedSeconds(DateTime now) async {
    final key = _dayKey(now);
    if (lastDay != null && lastDay != key) {
      usedSeconds = 0;
    }
    lastDay = key;
    return usedSeconds;
  }

  @override
  Future<void> saveDailyUsedSeconds(
    DateTime now,
    int totalSeconds, {
    int deltaSeconds = 0,
  }) async {
    saveCalls++;
    lastDay = _dayKey(now);
    usedSeconds = totalSeconds;
  }
}

class _FakeAudioBackend implements VrGigmeoutAudioBackend {
  final _pos = StreamController<Duration>.broadcast();
  final _dur = StreamController<Duration?>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _buffering = StreamController<bool>.broadcast();
  final _completed = StreamController<void>.broadcast();

  final List<String> playedIds = [];
  bool isPlaying = false;
  int pauseCount = 0;
  int stopCount = 0;
  Duration? lastSeek;
  bool Function()? lastIsAuthorized;

  void emitCompleted() => _completed.add(null);

  @override
  Stream<Duration> get positionStream => _pos.stream;
  @override
  Stream<Duration?> get durationStream => _dur.stream;
  @override
  Stream<bool> get playingStream => _playing.stream;
  @override
  Stream<bool> get bufferingStream => _buffering.stream;
  @override
  Stream<void> get completedStream => _completed.stream;

  @override
  Future<void> playTrack(
    VrMusicTrack track, {
    required bool Function() isAuthorized,
  }) async {
    playedIds.add(track.id);
    lastIsAuthorized = isAuthorized;
    isPlaying = true;
    _playing.add(true);
    _dur.add(track.duration);
  }

  @override
  Future<void> play() async {
    isPlaying = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> stop() async {
    stopCount++;
    isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    lastSeek = position;
    _pos.add(position);
  }

  @override
  void dispose() {
    _pos.close();
    _dur.close();
    _playing.close();
    _buffering.close();
    _completed.close();
  }
}

http.Client _mockCatalogHttp({
  int guestLimit = 10,
  int freemiumLimit = 30,
  int tickSec = 4,
}) {
  return MockClient((request) async {
    return http.Response(
      jsonEncode({
        'version': 1,
        'provider': 'gigmeout',
        'policy': {
          'guestDailyLimitSec': guestLimit,
          'freemiumDailyLimitSec': freemiumLimit,
          'tickSeconds': tickSec,
          'upgradeUrl': 'https://www.gigmeout.com/planes-de-suscripcion',
          'subscriptionName': 'Gig Music',
          'subscriptionPriceMxn': 80,
        },
        'genres': ['Ambient', 'Cumbia'],
        'items': [
          {
            'id': 'track_1',
            'title': 'Arena estelar',
            'artist': 'Serzen Montoya',
            'audioUrl': 'https://firebasestorage.googleapis.com/v0/b/gig-me-out.appspot.com/o/arena.mp3',
            'coverUrl': 'https://firebasestorage.googleapis.com/v0/b/gig-me-out.appspot.com/o/arena.jpg',
            'durationSec': 244,
            'genres': ['Ambient'],
            'isPublicDomain': false,
          },
          {
            'id': 'track_2',
            'title': 'Cumbia del oriente',
            'artist': 'GUARRO cumbia',
            'audioUrl': 'https://firebasestorage.googleapis.com/v0/b/gig-me-out.appspot.com/o/cumbia.mp3',
            'durationSec': 204,
            'genres': ['Cumbia'],
            'isPublicDomain': false,
          },
          {
            'id': 'track_pd',
            'title': 'Clair de Lune',
            'artist': 'Dominio Público',
            'audioUrl': 'https://upload.wikimedia.org/wikipedia/commons/clair.ogg',
            'durationSec': 180,
            'genres': ['Classical'],
            'isPublicDomain': true,
          },
        ],
      }),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
}

void main() {
  group('NeomVrGigmeoutDeckService', () {
    test('loads Cloud Function catalog, enforces guest freemium timer, and unlocks 50m on sign-in', () {
      fakeAsync((async) {
        var entitlement = const VrGigmeoutEntitlement(
          isAuthenticated: false,
          hasUnlimitedSubscription: false,
        );
        final quota = _FakeQuotaStore();
        final backend = _FakeAudioBackend();
        final now = DateTime(2026, 12, 18, 12, 0, 0);

        final deck = NeomVrGigmeoutDeckService(
          httpClient: _mockCatalogHttp(guestLimit: 20, freemiumLimit: 60, tickSec: 8),
          backend: backend,
          quotaStore: quota,
          entitlementResolver: () => entitlement,
          clock: () => now,
        );

        final exhaustedEvents = <VrMusicTrialStatus>[];
        final sub = deck.trialExhaustedStream.listen(exhaustedEvents.add);

        deck.ensureContinuousPlayback();
        async.flushMicrotasks();

        expect(deck.currentSnapshot.tracks.length, 3);
        expect(deck.currentSnapshot.currentTrack?.id, 'track_1');
        expect(deck.currentSnapshot.isPlaying, isTrue);
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.guestActive);
        expect(deck.currentSnapshot.dailyLimitSeconds, 20);

        // Advance 8 seconds -> flushes first CASETE tick window to quota store.
        async.elapse(const Duration(seconds: 8));
        expect(deck.currentSnapshot.dailyUsedSeconds, 8);
        expect(deck.currentSnapshot.remainingSeconds, 12);
        expect(quota.usedSeconds, 8);

        // Advance 12 more seconds -> hits guest 20s limit and auto-pauses.
        async.elapse(const Duration(seconds: 12));
        expect(deck.currentSnapshot.isPlaying, isFalse);
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.guestExhausted);
        expect(exhaustedEvents, [VrMusicTrialStatus.guestExhausted]);
        expect(backend.pauseCount, greaterThanOrEqualTo(1));
        expect(backend.lastIsAuthorized?.call(), isFalse);

        // Attempting to play while guest quota exhausted stays blocked.
        deck.play();
        async.flushMicrotasks();
        expect(deck.currentSnapshot.isPlaying, isFalse);

        // Sign in as registered freemium user -> limit expands to 60s!
        entitlement = const VrGigmeoutEntitlement(
          isAuthenticated: true,
          hasUnlimitedSubscription: false,
        );
        deck.refreshEntitlement();
        async.flushMicrotasks();
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.freemiumActive);
        expect(deck.currentSnapshot.dailyLimitSeconds, 60);
        expect(deck.currentSnapshot.remainingSeconds, 40);

        // Can now resume playing and advance automatically to next track on completion.
        deck.play();
        async.flushMicrotasks();
        expect(deck.currentSnapshot.isPlaying, isTrue);

        backend.emitCompleted();
        async.flushMicrotasks();
        expect(deck.currentSnapshot.currentTrack?.id, 'track_2');
        expect(backend.playedIds, ['track_1', 'track_1', 'track_2']);

        // Exhaust remaining 40s -> freemiumExhausted.
        async.elapse(const Duration(seconds: 40));
        expect(deck.currentSnapshot.isPlaying, isFalse);
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.freemiumExhausted);
        expect(exhaustedEvents.last, VrMusicTrialStatus.freemiumExhausted);

        sub.cancel();
        deck.dispose();
      });
    });

    test('public domain tracks and Gig Music subscribers never decrement daily quota', () {
      fakeAsync((async) {
        var entitlement = const VrGigmeoutEntitlement(
          isAuthenticated: false,
          hasUnlimitedSubscription: false,
        );
        final quota = _FakeQuotaStore();
        final backend = _FakeAudioBackend();

        final deck = NeomVrGigmeoutDeckService(
          httpClient: _mockCatalogHttp(guestLimit: 10, freemiumLimit: 30),
          backend: backend,
          quotaStore: quota,
          entitlementResolver: () => entitlement,
          clock: () => DateTime(2026, 12, 18, 12, 0, 0),
        );

        deck.loadCatalog();
        async.flushMicrotasks();

        // Play Public Domain track as guest -> unlimited & 0 quota consumed.
        deck.playTrackById('track_pd');
        async.flushMicrotasks();
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.unlimited);
        async.elapse(const Duration(seconds: 25));
        expect(deck.currentSnapshot.isPlaying, isTrue);
        expect(deck.currentSnapshot.dailyUsedSeconds, 0);

        // Switch to Gig Music paid subscriber on regular track -> unlimited.
        entitlement = const VrGigmeoutEntitlement(
          isAuthenticated: true,
          hasUnlimitedSubscription: true,
        );
        deck.playTrackById('track_1');
        async.flushMicrotasks();
        expect(deck.currentSnapshot.trialStatus, VrMusicTrialStatus.unlimited);
        async.elapse(const Duration(seconds: 25));
        expect(deck.currentSnapshot.isPlaying, isTrue);
        expect(deck.currentSnapshot.dailyUsedSeconds, 0);

        deck.dispose();
      });
    });
  });
}
