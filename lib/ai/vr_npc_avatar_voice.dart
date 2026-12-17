import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:neom_tts/reader_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vrlizate_assistant/vrlizate_assistant.dart';

export 'package:neom_tts/reader_tts.dart' show ReaderTtsVoice;

final _brand = RegExp(
  r'(?<![\p{L}\p{N}_])(?:VR[ -]?l[ií]zate|vi ar l[ií]zate)(?![\p{L}\p{N}_])',
  unicode: true,
  caseSensitive: false,
);
final _vr = RegExp(r'(?<![\p{L}\p{N}_])VR(?![\p{L}\p{N}_])', unicode: true);
bool _english(String language) =>
    language.toLowerCase().split(RegExp('[-_]')).first == 'en';

/// Spoken copy only. Keep UI text, identifiers, .vrlz and .vrlw untouched.
/// English synthesizers read the Spanish spelling as "vy-er-liz-ate".
String normalizeVrTtsPronunciation(String text, {String language = 'es-MX'}) {
  final english = _english(language);
  final brand = english
      ? 'Vee ar-lee-sah-teh'
      : language.replaceAll('_', '-').toLowerCase() == 'es-es'
      ? 'Viarlísate'
      : 'Viarlízate';
  return text
      .replaceAll(_brand, brand)
      .replaceAll(_vr, english ? 'V R' : 'Vi Ar');
}

/// Optional, host-owned recordings of authored lines. Each recording is
/// matched against the exact spoken script before the native TTS fallback.
abstract interface class VrNpcGuideAudio {
  Future<bool> play(
    String speaker,
    String text,
    String language,
    String gender,
  );
  Future<void> stop();
  void dispose();
}

/// Offline only. The local reader verifies installation and re-selects
/// the exact voice before each line, including after an avatar change.
class NeomNpcAvatarSpeechOutput implements VrAssistantSpeechOutput {
  NeomNpcAvatarSpeechOutput({
    ReaderTtsService? nativeSpeech,
    this.guideAudio,
    this.language = 'es-MX',
  }) : _speech = nativeSpeech ?? createLocalReaderTtsService();
  final ReaderTtsService _speech;
  final VrNpcGuideAudio? guideAudio;
  String language;
  bool useGuideAudio = false;
  int _epoch = 0;
  String gender = 'system';
  String? speakerKey;
  String? previewId;
  String? unavailableNotice;
  Future<String>? _engine;

  static int _stableSpeakerHash(String key) {
    var hash = 0x811c9dc5;
    for (final unit in key.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// Subtle, human-range pitch & speech-rate differentiation per NPC so nearby
  /// characters never sound like the exact same person even on devices with a
  /// small set of installed local speakers.
  @visibleForTesting
  static ({double pitch, double rate}) vocalProfileForSpeaker(
    String? speakerKey,
  ) {
    final clean = speakerKey?.trim();
    if (clean == null || clean.isEmpty) {
      return (pitch: 1.0, rate: 1.0);
    }
    const pitches = <double>[1.00, 0.93, 1.07, 0.96, 1.04, 0.90];
    const rates = <double>[1.00, 1.04, 0.96, 1.02, 0.98];
    final h = _stableSpeakerHash(clean);
    return (
      pitch: pitches[h % pitches.length],
      rate: rates[(h ~/ pitches.length) % rates.length],
    );
  }

  Future<List<ReaderTtsVoice>> spanishVoices() =>
      _speech.getLocalVoices(language: 'es');

  Future<List<ReaderTtsVoice>> localVoices() =>
      _speech.getLocalVoices(language: _english(language) ? 'en' : 'es');

  Future<void> prepare() async {
    final voices = await localVoices();
    if (voices.isEmpty) {
      throw ReaderTtsUnavailable(
        _english(language)
            ? 'No local English voice installed.'
            : 'Falta una voz española local.',
      );
    }
  }

  static Future<String> _engineId() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        return await const MethodChannel('flutter_tts')
                .invokeMethod<String>('getDefaultEngine') ??
            '';
      } on MissingPluginException {
        return '';
      } on PlatformException {
        return '';
      }
    }
    return defaultTargetPlatform.name;
  }

  // Preserve existing Spanish choices on upgrade.
  Future<String> _key(String gender, String locale) async {
    final engine = await (_engine ??= _engineId());
    final suffix = _english(locale) ? 'en.$gender' : gender;
    return 'vrlizate.npc.voz.$engine.$suffix';
  }

  Future<String?> assignedVoice(String gender) async {
    final locale = language;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(await _key(gender, locale));
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> assignVoice(String gender, String? voiceId) async {
    final key = await _key(gender, language);
    final prefs = await SharedPreferences.getInstance();
    if (voiceId == null) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, voiceId);
    }
  }

  @visibleForTesting
  static (ReaderTtsVoice, String)? choose(
    List<ReaderTtsVoice> voices,
    String gender,
    String? assignedId, {
    String engine = '',
    String language = 'es-MX',
    String? speakerKey,
  }) {
    final english = _english(language);
    final requested = english ? 'en' : 'es';
    final region = english ? 'en-us' : 'es-mx';
    final local = voices
        .where(
          (v) =>
              v.language.toLowerCase().split(RegExp('[-_]')).first == requested,
        )
        .toList();
    if (local.isEmpty) return null;
    int rank(ReaderTtsVoice v) =>
        v.language.replaceAll('_', '-').toLowerCase() == region ? 0 : 1;
    local.sort((a, b) {
      final languageOrder = rank(a).compareTo(rank(b));
      return languageOrder == 0 ? a.id.compareTo(b.id) : languageOrder;
    });
    for (final v in local) {
      if (v.id == assignedId) return (v, 'asignada');
    }

    ReaderTtsVoice pickForSpeaker(List<ReaderTtsVoice> pool) {
      final clean = speakerKey?.trim();
      if (clean == null || clean.isEmpty || pool.length <= 1) {
        return pool.first;
      }
      return pool[_stableSpeakerHash(clean) % pool.length];
    }

    if (gender != 'system') {
      final catalogMatches = local
          .where((v) => v.gender == gender)
          .toList(growable: false);
      if (catalogMatches.isNotEmpty) {
        return (pickForSpeaker(catalogMatches), 'catalogo');
      }
    }
    // Google languagepack-tts-es-us-108 & es-es local speaker packs.
    // The QA manifest records the speaker labels and the upstream digest.
    const googleUsSpeakers = {
      'es-us-x-esd-local': 'male',
      'es-us-x-esf-local': 'male',
      'es-us-x-esc-local': 'female',
      'es-us-x-sfb-local': 'female',
    };
    const googleEsSpeakers = {
      'es-es-x-eef-local': 'male',
      'es-es-x-eed-local': 'male',
      'es-es-x-eee-local': 'female',
      'es-es-x-eec-local': 'female',
    };
    // Google languagepack-tts-en-us-138, backend_pipeline.textproto.
    // Use only exact local IDs if the engine omits gender.
    const googleEnglish = {
      'en-us-x-jmp-local': 'male',
      'en-us-x-tme-local': 'male',
      'en-us-x-iod-local': 'male',
      'en-us-x-iof-local': 'male',
      'en-us-x-iol-local': 'male',
      'en-us-x-iom-local': 'male',
      'en-us-x-tpd-local': 'male',
      'en-us-x-hol-local': 'female',
      'en-us-x-sfg-local': 'female',
      'en-us-x-tfe-local': 'female',
      'en-us-x-iob-local': 'female',
      'en-us-x-iog-local': 'female',
      'en-us-x-ioh-local': 'female',
      'en-us-x-ioj-local': 'female',
      'en-us-x-iop-local': 'female',
      'en-us-x-tpc-local': 'female',
      'en-us-x-tpf-local': 'female',
    };
    if (engine == 'com.google.android.tts' && gender != 'system') {
      final googleMatches = <ReaderTtsVoice>[
        for (final voice in local)
          if ((voice.gender == null || voice.gender == 'unspecified') &&
              ((voice.language.replaceAll('_', '-').toLowerCase() == 'en-us' &&
                      googleEnglish[voice.name] == gender) ||
                  (voice.language.toLowerCase() == 'es-us' &&
                      googleUsSpeakers[voice.name] == gender) ||
                  (voice.language.toLowerCase() == 'es-es' &&
                      googleEsSpeakers[voice.name] == gender)))
            voice,
      ];
      if (googleMatches.isNotEmpty) {
        return (
          pickForSpeaker(googleMatches),
          english ? 'google_en_us_138' : 'google_es_us_108',
        );
      }
    }
    return gender == 'system'
        ? (pickForSpeaker(local), 'local_sin_perfil')
        : null;
  }

  @override
  Future<bool> speak(String text) async {
    final epoch = ++_epoch;
    unavailableNotice = null;
    final locale = language;
    final profile = gender;
    final speaker = speakerKey;
    final assigned = previewId ?? await assignedVoice(profile);
    if (_epoch != epoch) return false;
    // Keep the common recorded path free of system voice enumeration. A
    // removed voice must not suppress the guide when Settings says Automatic.
    late final catalog = _speech.getLocalVoices(
      language: _english(locale) ? 'en' : 'es',
    );
    final explicit = assigned != null &&
            (await catalog).any((v) => v.id == assigned)
        ? assigned
        : null;
    if (_epoch != epoch) return false;
    final bank = guideAudio;
    if (useGuideAudio && bank != null && explicit == null && speaker != null) {
      try {
        final played = await bank.play(speaker, text, locale, profile);
        if (_epoch != epoch) return false;
        if (played) return true;
      } catch (_) {
        if (_epoch != epoch) return false;
        // An unavailable clip must not prevent native narration.
      }
    }
    final voices = await catalog;
    if (_epoch != epoch) return false;
    final engine = await (_engine ??= _engineId());
    if (_epoch != epoch) return false;
    final selection = choose(
      voices,
      profile,
      explicit,
      engine: engine,
      language: locale,
      speakerKey: explicit == null ? speaker : null,
    );
    if (selection == null) {
      unavailableNotice = _english(locale)
          ? 'Select a local English voice in Settings → Avatar voices.'
          : 'Selecciona una voz local para este personaje en Ajustes → Voces de los avatares.';
      debugPrint('[VR-NPC] tts no_local_match profile=$profile');
      return false;
    }
    final (voice, source) = selection;
    final vocal = vocalProfileForSpeaker(speaker);
    final spokenText = normalizeVrTtsPronunciation(
      text,
      language: voice.language,
    );
    debugPrint(
      '[VR-NPC] tts profile=$profile speaker=${speaker ?? '-'} source=$source '
      'voice=${voice.id} locale=${voice.language} '
      'pitch=${vocal.pitch.toStringAsFixed(2)} rate=${vocal.rate.toStringAsFixed(2)}',
    );
    final result = await _speech.speak(
      spokenText,
      voiceId: voice.id,
      language: voice.language,
      rate: vocal.rate,
      pitch: vocal.pitch,
    );
    return _epoch == epoch && result == ReaderSpeechOutcome.completed;
  }

  @override
  Future<void> stop() async {
    _epoch++;
    await Future.wait([
      _speech.stop(),
      if (guideAudio != null) guideAudio!.stop(),
    ]);
  }

  @override
  void dispose() {
    _epoch++;
    guideAudio?.dispose();
    unawaited(_speech.dispose());
  }
}
