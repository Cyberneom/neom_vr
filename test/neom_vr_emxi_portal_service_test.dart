import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neom_vr/neom_vr_ecosystem.dart';
import 'package:vrlizate_core/vrlizate_core.dart';

class _FakeNupaleQuotaStore implements VrEmxiNupaleQuotaStore {
  int used = 0;

  @override
  Future<int> loadDailyReadSeconds(DateTime now) async => used;

  @override
  Future<void> saveDailyReadSeconds(
    DateTime now,
    int totalSeconds, {
    int deltaSeconds = 0,
  }) async {
    used = totalSeconds;
  }
}

void main() {
  group('NeomVrEmxiPortalService', () {
    test('loads EMXI books/posts/events and enforces NUPALE 40% page cap and daily timer', () async {
      var unlimited = false;
      final quota = _FakeNupaleQuotaStore();
      final mockHttp = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'version': 1,
            'provider': 'emxi',
            'policy': {
              'dailyFreeSeconds': 60,
              'sampleMaxPages': 40,
              'samplePercentage': 0.40,
              'tickSeconds': 10,
              'upgradeUrl': 'https://emxi.org/subscription/plans',
              'subscriptionName': 'EMXI Lecturas',
              'subscriptionPriceMxn': 59,
            },
            'genres': ['Poesía', 'Ficción'],
            'books': [
              {
                'id': 'b1',
                'title': 'ARDE',
                'author': 'Quecha G',
                'pdfUrl': 'https://firebasestorage.googleapis.com/o/arde.pdf',
                'coverUrl': 'https://firebasestorage.googleapis.com/o/arde.jpg',
                'pageCount': 120,
                'genres': ['Poesía'],
                'isPublicDomain': false,
              },
              {
                'id': 'b_pd',
                'title': 'Mujercitas',
                'author': 'Louisa May Alcott',
                'pdfUrl': 'https://firebasestorage.googleapis.com/o/mujercitas.pdf',
                'pageCount': 220,
                'isPublicDomain': true,
              },
            ],
            'posts': [
              {
                'id': 'p1',
                'authorName': 'EMXI Lecturas',
                'caption': 'Reto lector 2027',
                'mediaUrl': 'https://firebasestorage.googleapis.com/o/p1.png',
                'likesCount': 18,
                'commentsCount': 3,
              },
            ],
            'events': [
              {
                'id': 'e1',
                'title': 'Micrófono Abierto EMXI',
                'hostName': 'EMXI',
                'isOnline': true,
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final service = NeomVrEmxiPortalService(
        httpClient: mockHttp,
        quotaStore: quota,
        unlimitedEntitlementResolver: () => unlimited,
        clock: () => DateTime(2026, 12, 18, 15, 0, 0),
      );

      final snap = await service.loadPortal();
      expect(snap.books.length, 2);
      expect(snap.posts.length, 1);
      expect(snap.events.length, 1);

      final book = snap.books.first;
      final pdBook = snap.books.last;

      // Freemium sample cap: 40% capped at 40 pages; public domain is full.
      expect(service.allowedMaxPagesForBook(book, totalPages: 50), 20);
      expect(service.allowedMaxPagesForBook(book, totalPages: 150), 40);
      expect(service.allowedMaxPagesForBook(pdBook, totalPages: 220), 220);

      // Record active reading seconds until daily limit (60s) is reached.
      final mid = await service.recordReadingSeconds(30, book: book);
      expect(mid, VrEmxiReadingTrialStatus.active);
      expect(service.currentSnapshot.remainingSeconds, 30);

      final end = await service.recordReadingSeconds(30, book: book);
      expect(end, VrEmxiReadingTrialStatus.timeExhausted);
      expect(service.currentSnapshot.isTimeExhausted, isTrue);

      // Upgrading to EMXI Lecturas unlocks unlimited pages & time immediately.
      unlimited = true;
      await service.refreshEntitlement();
      expect(service.currentSnapshot.isUnlimited, isTrue);
      expect(service.allowedMaxPagesForBook(book, totalPages: 150), 150);

      service.dispose();
    });
  });
}
