import 'package:sint/sint.dart';
import 'package:vrlizate_ble/vrlizate_ble.dart';
import 'package:vrlizate_commons/vrlizate_commons.dart' show VrDependencyBinder;
import 'package:vrlizate_core/vrlizate_core.dart'
    show VrAuthService, VrEmxiPortalService, VrMusicDeckService;
import 'package:vrlizate_joystick/vrlizate_joystick.dart';
import 'package:vrlizate_scene/vrlizate_scene.dart';
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

import '../ai/itzli_vr_assistant.dart';
import '../ai/vr_app_assistant.dart';
import '../ai/vr_assistant_voice.dart';
import '../ai/vr_embedded_saia_provider.dart';
import '../ble/neom_ble_gatt_peripheral_adapter.dart';
import '../ecosystem/auth/neom_vr_auth_service.dart';
import '../ecosystem/auth/vr_ecosystem_session.dart';
import '../ecosystem/emxi/neom_vr_emxi_portal_service.dart';
import '../ecosystem/music/neom_vr_gigmeout_deck_service.dart';

/// SINT 2.0.0 host bindings for registering [VrEcosystemSession] and
/// [VrAppAssistant] in the dependency graph while preserving ownership rules.
class NeomVrHostBindings extends BindingsInterface<void> {
  NeomVrHostBindings({
    VrEcosystemSession? ecosystemSession,
    VrAppAssistant? assistant,
  }) : ecosystemSession =
           ecosystemSession ?? VrEcosystemSession(backendReady: false),
       assistant = assistant ?? VrAppAssistant() {
    registerSdkIntegrations();
  }

  /// Registers Open Neom default factories (`ItzliVrAssistant`, `neom_ble`,
  /// `speech_to_text` + `neom_tts`, and `1D`/`2D`/`3D` `VrEmbeddedSaiaRuntime`
  /// co-processors) into VRlizate SDK extension hooks.
  static void registerSdkIntegrations() {
    VrVoiceIntentRouter.defaultFactory = ItzliVrAssistant.new;
    VrBleGattPeripheralAdapter.defaultFactory ??=
        NeomBleGattPeripheralAdapter.new;
    VrDesktopBeaconStation.defaultAiInferenceHandler ??=
        VrEmbeddedSaiaRuntime.instance.handleDesktopFaroRequest;
    VrDesktopBeaconStation.defaultAiStatusProvider ??=
        VrEmbeddedSaiaRuntime.instance.buildStatusSnapshot;
    VrJoystickAiCoProcessor.defaultCoProcessor ??=
        VrEmbeddedSaiaRuntime.instance.buildJoystickCoProcessor();
    StereoSceneView.onGlobalQualityStepDown ??= (nextPreset) {
      VrEmbeddedSaiaRuntime.instance.notifyThermalStepDown(
        steppedDownToLow: nextPreset.tier == VrQualityTier.low,
      );
    };
    VrThermalGovernor.onGlobalThermalEvent ??= (event) {
      VrEmbeddedSaiaRuntime.instance.notifyThermalStepDown(
        steppedDownToLow: event.newPreset.tier == VrQualityTier.low,
      );
    };
    registerNeomVrSpeechDefaults();
  }

  final VrEcosystemSession ecosystemSession;
  final VrAppAssistant assistant;

  NeomVrAuthService? _ownedAuthService;
  NeomVrGigmeoutDeckService? _ownedMusicDeckService;
  NeomVrEmxiPortalService? _ownedEmxiPortalService;
  bool _ownsEcosystemBinding = false;
  bool _ownsAssistantBinding = false;
  bool _ownsAuthBinding = false;
  bool _ownsMusicDeckBinding = false;
  bool _ownsEmxiPortalBinding = false;

  bool get ownsEcosystemBinding => _ownsEcosystemBinding;
  bool get ownsAssistantBinding => _ownsAssistantBinding;
  bool get ownsAuthBinding => _ownsAuthBinding;
  bool get ownsMusicDeckBinding => _ownsMusicDeckBinding;
  bool get ownsEmxiPortalBinding => _ownsEmxiPortalBinding;

  @override
  void dependencies() {
    if (!Sint.isRegistered<VrEcosystemSession>()) {
      Sint.put<VrEcosystemSession>(ecosystemSession);
      _ownsEcosystemBinding = true;
    }
    if (!Sint.isRegistered<VrAppAssistant>()) {
      Sint.put<VrAppAssistant>(assistant);
      _ownsAssistantBinding = true;
    }
    if (!Sint.isRegistered<VrAuthService>()) {
      final auth = _ownedAuthService ??= NeomVrAuthService(
        session: ecosystemSession,
      );
      VrDependencyBinder.putContract<VrAuthService, NeomVrAuthService>(
        auth,
        permanent: true,
      );
      _ownsAuthBinding = true;
    }
    if (!Sint.isRegistered<VrMusicDeckService>()) {
      final deck = _ownedMusicDeckService ??= NeomVrGigmeoutDeckService(
        session: ecosystemSession,
      );
      VrDependencyBinder.putContract<
        VrMusicDeckService,
        NeomVrGigmeoutDeckService
      >(deck, permanent: true);
      _ownsMusicDeckBinding = true;
    }
    if (!Sint.isRegistered<VrEmxiPortalService>()) {
      final emxi = _ownedEmxiPortalService ??= NeomVrEmxiPortalService(
        session: ecosystemSession,
      );
      VrDependencyBinder.putContract<
        VrEmxiPortalService,
        NeomVrEmxiPortalService
      >(emxi, permanent: true);
      _ownsEmxiPortalBinding = true;
    }
  }

  /// Convenience helper that invokes [dependencies] and returns `this`.
  NeomVrHostBindings register() {
    dependencies();
    return this;
  }

  /// Unregisters only the bindings registered by this instance.
  void unregister() {
    unregisterOwned(
      ecosystemSession: ecosystemSession,
      assistant: assistant,
      authService: _ownedAuthService,
      musicDeckService: _ownedMusicDeckService,
      emxiPortalService: _ownedEmxiPortalService,
      ownsEcosystemBinding: _ownsEcosystemBinding,
      ownsAssistantBinding: _ownsAssistantBinding,
      ownsAuthBinding: _ownsAuthBinding,
      ownsMusicDeckBinding: _ownsMusicDeckBinding,
      ownsEmxiPortalBinding: _ownsEmxiPortalBinding,
    );
    _ownedAuthService?.dispose();
    _ownedAuthService = null;
    _ownedMusicDeckService?.dispose();
    _ownedMusicDeckService = null;
    _ownedEmxiPortalService?.dispose();
    _ownedEmxiPortalService = null;
    _ownsEcosystemBinding = false;
    _ownsAssistantBinding = false;
    _ownsAuthBinding = false;
    _ownsMusicDeckBinding = false;
    _ownsEmxiPortalBinding = false;
  }

  /// Removes owned [VrEcosystemSession], [VrAppAssistant], [VrAuthService],
  /// [VrMusicDeckService], and [VrEmxiPortalService] registrations without
  /// disturbing foreign replacements.
  static void unregisterOwned({
    VrEcosystemSession? ecosystemSession,
    VrAppAssistant? assistant,
    VrAuthService? authService,
    VrMusicDeckService? musicDeckService,
    VrEmxiPortalService? emxiPortalService,
    bool ownsEcosystemBinding = true,
    bool ownsAssistantBinding = true,
    bool ownsAuthBinding = true,
    bool ownsMusicDeckBinding = true,
    bool ownsEmxiPortalBinding = true,
  }) {
    if (ownsEcosystemBinding &&
        ecosystemSession != null &&
        Sint.isRegistered<VrEcosystemSession>() &&
        identical(Sint.find<VrEcosystemSession>(), ecosystemSession)) {
      Sint.delete<VrEcosystemSession>();
    }
    if (ownsAssistantBinding &&
        assistant != null &&
        Sint.isRegistered<VrAppAssistant>() &&
        identical(Sint.find<VrAppAssistant>(), assistant)) {
      Sint.delete<VrAppAssistant>();
    }
    if (ownsAuthBinding &&
        authService != null &&
        Sint.isRegistered<VrAuthService>() &&
        identical(Sint.find<VrAuthService>(), authService)) {
      Sint.delete<VrAuthService>(force: true);
      if (authService is NeomVrAuthService &&
          Sint.isRegistered<NeomVrAuthService>() &&
          identical(Sint.find<NeomVrAuthService>(), authService)) {
        Sint.delete<NeomVrAuthService>(force: true);
      }
    }
    if (ownsMusicDeckBinding &&
        musicDeckService != null &&
        Sint.isRegistered<VrMusicDeckService>() &&
        identical(Sint.find<VrMusicDeckService>(), musicDeckService)) {
      Sint.delete<VrMusicDeckService>(force: true);
      if (musicDeckService is NeomVrGigmeoutDeckService &&
          Sint.isRegistered<NeomVrGigmeoutDeckService>() &&
          identical(
            Sint.find<NeomVrGigmeoutDeckService>(),
            musicDeckService,
          )) {
        Sint.delete<NeomVrGigmeoutDeckService>(force: true);
      }
    }
    if (ownsEmxiPortalBinding &&
        emxiPortalService != null &&
        Sint.isRegistered<VrEmxiPortalService>() &&
        identical(Sint.find<VrEmxiPortalService>(), emxiPortalService)) {
      Sint.delete<VrEmxiPortalService>(force: true);
      if (emxiPortalService is NeomVrEmxiPortalService &&
          Sint.isRegistered<NeomVrEmxiPortalService>() &&
          identical(
            Sint.find<NeomVrEmxiPortalService>(),
            emxiPortalService,
          )) {
        Sint.delete<NeomVrEmxiPortalService>(force: true);
      }
    }
  }
}
