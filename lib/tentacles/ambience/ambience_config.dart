import 'dart:ui' show Color;

/// How the player's footsteps sound on a map. Files live in assets/audio/.
class Footsteps {
  const Footsteps(
      this.files, {
        this.loop = false,
        this.interval = 0.34,
        this.volume = 0.6,
      });

  final List<String> files;

  /// true  = one clip that loops while the player walks (pauses when he stops).
  ///         Use this if the file contains several steps.
  /// false = one clip PER STEP, played every [interval] seconds while walking
  ///         (a random file from [files] each time). Use this for single steps.
  final bool loop;
  final double interval;
  final double volume;

  // If walking_in_snow_3.mp3 is a single footstep, change to:
  // Footsteps(['walking_in_snow_3.mp3'], interval: 0.36, volume: 0.7)
  static const snow =
  Footsteps(['walking_in_snow_three.mp3'], loop: true, volume: 0.7);

  // Add these files when you have them (missing files are logged once, no crash)
  // Single steps, trimmed so the sound starts right on the step.
  // wood_02 is the same step at a slightly lower pitch, for variety.
  static const wood = Footsteps(
      ['wood_01.wav', 'wood_02.wav'],
      interval: 0.34, volume: 0.5);
  static const tile = Footsteps(
      ['walking_in_snow_two.mp3', 'walking_in_snow_four.mp3'],
      interval: 0.32, volume: 0.5);
  static const concrete = Footsteps(
      ['walking_in_snow_two.mp3', 'walking_in_snow_four.mp3'],
      interval: 0.32, volume: 0.5);
}

/// The "look and sound" of a map.
class MapAmbience {
  const MapAmbience({
    this.snow = 0,
    this.wind = 0.3,
    this.darkness = 0,
    this.tint = const Color(0xFF050818),
    this.playerLight = 0,
    this.footsteps,
    this.ambientLoop,
    this.ambientVolume = 0.35,
  });

  /// 0 = no snow, 1 = blizzard.
  final double snow;

  /// Sideways drift of the snow, 0..1.
  final double wind;

  /// 0 = normal brightness, 1 = pitch black.
  final double darkness;

  /// Colour of the darkness (dark blue = night).
  final Color tint;

  /// Radius (world pixels) of a soft light that follows the player. 0 = none.
  final double playerLight;

  final Footsteps? footsteps;

  /// Looping background sound for the map (assets/audio/), e.g. wind.
  final String? ambientLoop;
  final double ambientVolume;

  static const none = MapAmbience();
}

class AmbienceRule {
  const AmbienceRule(
      this.maps,
      this.ambience, {
        this.minScene,
        this.maxScene,
        this.requires = const [],
        this.forbids = const [],
      });

  /// Map names without .tmx. 'road_*' matches every map starting with road_.
  /// '*' matches every map.
  final List<String> maps;
  final MapAmbience ambience;
  final int? minScene;
  final int? maxScene;
  final List<String> requires;
  final List<String> forbids;

  static String norm(String m) {
    var x = m.replaceAll('\\', '/').split('/').last.toLowerCase();
    if (x.endsWith('.tmx')) x = x.substring(0, x.length - 4);
    return x;
  }

  static bool _nameMatches(String pattern, String map) {
    if (pattern.endsWith('*')) {
      return map.startsWith(norm(pattern.substring(0, pattern.length - 1)));
    }
    return norm(pattern) == map;
  }

  bool matches(String mapFile, int scene, Set<String> flags) {
    final m = norm(mapFile);
    if (!maps.any((p) => _nameMatches(p, m))) return false;
    if (minScene != null && scene < minScene!) return false;
    if (maxScene != null && scene > maxScene!) return false;
    for (final f in requires) {
      if (!flags.contains(f)) return false;
    }
    for (final f in forbids) {
      if (flags.contains(f)) return false;
    }
    return true;
  }
}

/// THE CONTROLLER TABLE. First matching rule wins, so list specific rules
/// first and the catch-all last. Edit freely.
class AmbienceTable {
  // Outdoor maps (names from your logs; 'outside_*' and 'road_*' are wildcards)
  static const List<String> outside = ['outside_*', 'road_*', 'schop_one'];

  static const snowyDusk = MapAmbience(
    snow: 0.85,
    wind: 0.3,
    darkness: 0.65,
    footsteps: Footsteps.snow,
  );
  static const snowyNight = MapAmbience(
    snow: 0.95,
    wind: 0.5,
    darkness: 0.8,
    playerLight: 80,
    footsteps: Footsteps.snow,
    // ambientLoop: 'wind_loop.mp3',   // optional, add the file first
  );
  static const snowyDawn = MapAmbience(
    snow: 0.6,
    wind: 0.2,
    darkness: 0.15,
    footsteps: Footsteps.snow,
  );

  static const List<AmbienceRule> rules = [
    // --- outside, by story scene ---
    AmbienceRule(outside, snowyDusk, maxScene: 4), // leaving work, cafe
    AmbienceRule(outside, snowyNight, minScene: 5, maxScene: 7), // walking home
    AmbienceRule(outside, snowyDawn, minScene: 8, maxScene: 9), // morning
    AmbienceRule(outside, snowyNight, minScene: 10), // heading to Hadel's

    // --- per-map overrides go above the catch-all, e.g. ---
    // AmbienceRule(['cafe'], MapAmbience(footsteps: Footsteps.tile)),

    // --- everything else (indoors) ---
    AmbienceRule(['*'], MapAmbience(footsteps: Footsteps.wood)),
  ];

  static MapAmbience match(String mapFile, int scene, Set<String> flags) {
    for (final r in rules) {
      if (r.matches(mapFile, scene, flags)) return r.ambience;
    }
    return MapAmbience.none;
  }
}