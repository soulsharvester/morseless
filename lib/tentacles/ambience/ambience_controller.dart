import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flame/components.dart';
import 'package:flame_audio/flame_audio.dart';
import 'package:flame_tiled/flame_tiled.dart';
import 'package:flutter/foundation.dart';

import '../morseless_game.dart';
import 'ambience_config.dart';

/// A light placed on a map (from the Tiled "Lights" layer or from code).
class AmbienceLight {
  AmbienceLight({
    required this.position,
    this.radius = 90,
    this.color = const ui.Color(0xFFFFC66E),
    this.intensity = 1.0,
    this.flicker = 0.0,
    this.minScene,
    this.maxScene,
  });

  final Vector2 position; // world coordinates
  final double radius; // world pixels
  final ui.Color color;
  final double intensity; // 0..1
  final double flicker; // 0 = steady, 1 = very flickery
  final int? minScene;
  final int? maxScene;

  bool isOn(int scene) =>
      (minScene == null || scene >= minScene!) &&
          (maxScene == null || scene <= maxScene!);
}

/// Decides, per map and scene, what weather / darkness / lights / sounds are
/// active. Add it once to the game: `await add(ambience);` (see PATCHES.md).
class AmbienceController extends Component with HasGameRef<MorselessGame> {
  // ---- read by AmbienceLayer ----
  double darkness = 0;
  double snowAmount = 0;
  double wind = 0;
  double playerLight = 0;
  ui.Color tint = const ui.Color(0xFF050818);
  double time = 0;
  final List<AmbienceLight> lights = [];

  /// Force a look regardless of the table (null = use the table again).
  /// e.g. ambience.forced = MapAmbience(darkness: 0.9, playerLight: 50);
  MapAmbience? forced;

  MapAmbience _target = MapAmbience.none;
  String _lastKey = '';
  String _lastMap = '';

  @override
  Future<void> onLoad() async {
    gameRef.camera.viewport.add(AmbienceLayer(this));
  }

  @override
  void onRemove() {
    _stopStepAudio();
    _stopAmbientAudio();
    for (final pool in _stepPools.values) {
      pool.then((p) => p.dispose()).catchError((_) {});
    }
    super.onRemove();
  }

  void addLight(AmbienceLight l) => lights.add(l);

  @override
  void update(double dt) {
    super.update(dt);
    time += dt;
    _poll();

    final k = math.min(1.0, dt * 2.5);
    darkness += (_target.darkness - darkness) * k;
    snowAmount += (_target.snow - snowAmount) * k;
    wind += (_target.wind - wind) * k;
    playerLight += (_target.playerLight - playerLight) * k;

    _updateFootsteps(dt);
  }

  // -------------------------------------------------------------------------
  // Which ambience applies right now?
  // -------------------------------------------------------------------------
  void _poll() {
    final map = gameRef.currentMapFile;
    final key = '$map|${gameRef.currentScene}|${gameRef.storyFlags.length}|'
        '${identityHashCode(forced)}';
    if (key == _lastKey) return;
    _lastKey = key;

    if (map != _lastMap) {
      _lastMap = map;
      _loadLights();
    }

    final next = forced ??
        AmbienceTable.match(map, gameRef.currentScene, gameRef.storyFlags);
    final oldFootsteps = _target.footsteps;
    final oldLoop = _target.ambientLoop;
    _target = next;
    tint = next.tint;

    if (!identical(next.footsteps, oldFootsteps)) _stopStepAudio();
    if (next.ambientLoop != oldLoop) {
      _startAmbientAudio(next.ambientLoop, next.ambientVolume);
    }
    if (kDebugMode) {
      debugPrint('[ambience] $map scene=${gameRef.currentScene}: '
          'snow=${next.snow} dark=${next.darkness} '
          'steps=${next.footsteps?.files.first} loop=${next.ambientLoop}');
    }
  }

  // -------------------------------------------------------------------------
  // Lights from the Tiled object layer "Lights"
  //   x,y,w,h  position/size (the CENTRE is the light centre; points work too)
  //   radius (number, default = half the object size, or 90)
  //   color (STRING property like "#FFC66E", default warm yellow)
  //   intensity (0..1, default 1)   flicker (0..1, default 0)
  //   minScene / maxScene (int, optional: only lit in those scenes)
  // -------------------------------------------------------------------------
  void _loadLights() {
    lights.clear();
    final group = gameRef.currentMap?.tileMap.getLayer<ObjectGroup>('Lights');
    if (group == null) return;
    for (final o in group.objects) {
      final half = math.max(o.width, o.height) / 2;
      lights.add(AmbienceLight(
        position: Vector2(o.x + o.width / 2, o.y + o.height / 2),
        radius: _num(o, 'radius') ?? (half > 0 ? half : 90),
        color: _color(_raw(o, 'color'), const ui.Color(0xFFFFC66E)),
        intensity: (_num(o, 'intensity') ?? 1.0).clamp(0.0, 1.0),
        flicker: (_num(o, 'flicker') ?? 0.0).clamp(0.0, 1.0),
        minScene: _num(o, 'minScene')?.round(),
        maxScene: _num(o, 'maxScene')?.round(),
      ));
    }
    if (kDebugMode) debugPrint('[ambience] ${lights.length} lights loaded');
  }

  Object? _raw(TiledObject o, String name) {
    try {
      return o.properties.getValue<Object>(name);
    } catch (_) {
      return null;
    }
  }

  double? _num(TiledObject o, String name) {
    final v = _raw(o, name);
    return v is num ? v.toDouble() : null;
  }

  ui.Color _color(Object? raw, ui.Color fallback) {
    if (raw == null) return fallback;
    var h = raw.toString().trim().replaceFirst('#', '');
    if (h.length == 6) h = 'FF$h';
    final v = int.tryParse(h, radix: 16);
    return v == null ? fallback : ui.Color(v);
  }

  // -------------------------------------------------------------------------
  // Footsteps
  // -------------------------------------------------------------------------
  Vector2? _lastPlayerPos;
  double _stepTimer = 0;
  final math.Random _rng = math.Random();
  final Set<String> _warned = {};

  // audioplayers' AudioPlayer is kept as `dynamic` so this file needs no
  // direct audioplayers import.
  dynamic _loopPlayer;
  bool _loopStarting = false;
  bool _loopPlaying = false;
  int _stepGen = 0;

  // One-shot steps use an AudioPool (see the flame_audio docs, "AudioPool"):
  // start() returns a stop function, so we can cut steps when the player stops.
  final Map<String, Future<AudioPool>> _stepPools = {};
  final List<StopFunction> _activeSteps = [];
  bool _stepping = false;

  bool _playerMoving(double dt) {
    try {
      final p = gameRef.player;
      final now = p.position.clone();
      final last = _lastPlayerPos;
      _lastPlayerPos = now;
      if (last == null || dt <= 0) return false;
      if (!p.canMove ||
          gameRef.isTransitioning.value ||
          gameRef.isCutsceneActive ||
          gameRef.isDialogueOpen) {
        return false;
      }
      // walking is 300 px/s; pushing against a wall is ~0
      return now.distanceTo(last) / dt > 30;
    } catch (_) {
      return false; // player not created yet
    }
  }

  void _updateFootsteps(double dt) {
    final moving = _playerMoving(dt);
    final f = _target.footsteps;
    if (f == null || f.files.isEmpty) {
      _pauseLoop();
      _stopSteps();
      return;
    }
    if (f.loop) {
      if (moving) {
        _resumeLoop(f);
      } else {
        _pauseLoop();
      }
    } else {
      _stepping = moving;
      if (moving) {
        _stepTimer -= dt;
        if (_stepTimer <= 0) {
          _stepTimer = f.interval;
          _playOnce(f.files[_rng.nextInt(f.files.length)], f.volume);
        }
      } else {
        _stepTimer = 0;
        _stopSteps(); // cut the step that is still playing
      }
    }
  }

  Future<void> _playOnce(String file, double volume) async {
    try {
      final pool = await (_stepPools[file] ??=
          FlameAudio.createPool(file, maxPlayers: 4));
      final stop = await pool.start(volume: volume);
      // The player may have stopped while the sound was starting.
      if (!_stepping) {
        await stop();
        return;
      }
      _activeSteps.add(stop);
      if (_activeSteps.length > 4) _activeSteps.removeAt(0);
    } catch (e) {
      _warnOnce(file, e);
    }
  }

  void _stopSteps() {
    if (_activeSteps.isEmpty) return;
    for (final stop in _activeSteps) {
      stop().catchError((_) {});
    }
    _activeSteps.clear();
  }

  Future<void> _resumeLoop(Footsteps f) async {
    if (_loopPlaying || _loopStarting) return;
    _loopPlaying = true;
    final gen = _stepGen;
    try {
      if (_loopPlayer == null) {
        _loopStarting = true;
        final p = await FlameAudio.loop(f.files.first, volume: f.volume);
        _loopStarting = false;
        if (gen != _stepGen) {
          await p.stop();
          await p.dispose();
          return;
        }
        _loopPlayer = p;
        if (!_loopPlaying) await p.pause(); // he stopped while it was loading
      } else {
        await _loopPlayer.resume();
      }
    } catch (e) {
      _loopStarting = false;
      _loopPlayer = null;
      _loopPlaying = false;
      _warnOnce(f.files.first, e);
    }
  }

  Future<void> _pauseLoop() async {
    if (!_loopPlaying) return;
    _loopPlaying = false;
    try {
      await _loopPlayer?.pause();
    } catch (_) {}
  }

  Future<void> _stopStepAudio() async {
    _stopSteps();
    _stepGen++;
    final p = _loopPlayer;
    _loopPlayer = null;
    _loopPlaying = false;
    _loopStarting = false;
    try {
      await p?.stop();
      await p?.dispose();
    } catch (_) {}
  }

  // -------------------------------------------------------------------------
  // Ambient loop (wind etc.)
  // -------------------------------------------------------------------------
  dynamic _ambPlayer;
  int _ambGen = 0;

  Future<void> _stopAmbientAudio() async {
    _ambGen++;
    final p = _ambPlayer;
    _ambPlayer = null;
    try {
      await p?.stop();
      await p?.dispose();
    } catch (_) {}
  }

  Future<void> _startAmbientAudio(String? file, double volume) async {
    await _stopAmbientAudio();
    if (file == null) return;
    final gen = _ambGen;
    try {
      final p = await FlameAudio.loop(file, volume: volume);
      if (gen != _ambGen) {
        await p.stop();
        await p.dispose();
        return;
      }
      _ambPlayer = p;
    } catch (e) {
      _warnOnce(file, e);
    }
  }

  void _warnOnce(String file, Object e) {
    if (_warned.add(file)) {
      debugPrint('[ambience] could not play "$file" (is it in assets/audio/ '
          'and listed in pubspec.yaml?): $e');
    }
  }
}

// ===========================================================================
// Drawing: snow + darkness + lights, in screen space ABOVE the map and
// BELOW every Flutter overlay (dialogue, cutscenes, jumpscares, transition).
// ===========================================================================
class AmbienceLayer extends Component with HasGameRef<MorselessGame> {
  AmbienceLayer(this.c);

  final AmbienceController c;
  final _SnowField _snow = _SnowField();
  final ui.Paint _flakePaint = ui.Paint()..isAntiAlias = false;

  @override
  void update(double dt) {
    _snow.update(dt, gameRef.canvasSize, c.snowAmount, c.wind);
  }

  @override
  void render(ui.Canvas canvas) {
    final size = gameRef.canvasSize;
    final rect = ui.Rect.fromLTWH(0, 0, size.x, size.y);

    _snow.render(canvas, _flakePaint);

    final d = c.darkness.clamp(0.0, 1.0);
    if (d < 0.01) return;

    final cam = gameRef.camera.viewfinder;
    final zoom = cam.zoom;
    ui.Offset toScreen(Vector2 w) => ui.Offset(
      (w.x - cam.position.x) * zoom + size.x / 2,
      (w.y - cam.position.y) * zoom + size.y / 2,
    );

    final holes = <_Hole>[];
    final scene = gameRef.currentScene;
    var i = 0;
    for (final l in c.lights) {
      i++;
      if (!l.isOn(scene)) continue;
      final flick = l.flicker == 0
          ? 1.0
          : 1 +
          math.sin(c.time * (8 + i * 1.7)) * 0.05 * l.flicker +
          math.sin(c.time * 23 + i) * 0.04 * l.flicker;
      holes.add(_Hole(toScreen(l.position), l.radius * zoom * flick,
          l.intensity, l.color));
    }
    if (c.playerLight > 1) {
      try {
        final p = gameRef.player;
        holes.add(_Hole(toScreen(p.position + Vector2(12, 30)),
            c.playerLight * zoom, 0.9, const ui.Color(0xFFFFE2B0)));
      } catch (_) {}
    }

    // Dark layer with soft holes punched out for each light.
    canvas.saveLayer(rect, ui.Paint());
    canvas.drawRect(rect, ui.Paint()..color = c.tint.withOpacity(d));
    for (final h in holes) {
      canvas.drawCircle(
        h.center,
        h.radius,
        ui.Paint()
          ..blendMode = ui.BlendMode.dstOut
          ..shader = ui.Gradient.radial(
            h.center,
            h.radius,
            [
              const ui.Color(0xFFFFFFFF).withOpacity(h.strength),
              const ui.Color(0xFFFFFFFF).withOpacity(h.strength * 0.55),
              const ui.Color(0x00FFFFFF),
            ],
            [0.0, 0.55, 1.0],
          ),
      );
    }
    canvas.restore();

    // Warm glow on top of the lit area.
    for (final h in holes) {
      canvas.drawCircle(
        h.center,
        h.radius,
        ui.Paint()
          ..blendMode = ui.BlendMode.plus
          ..shader = ui.Gradient.radial(
            h.center,
            h.radius,
            [
              h.color.withOpacity((0.22 * d * h.strength).clamp(0.0, 1.0)),
              h.color.withOpacity(0),
            ],
            [0.0, 1.0],
          ),
      );
    }
  }
}

class _Hole {
  _Hole(this.center, this.radius, this.strength, this.color);
  final ui.Offset center;
  final double radius;
  final double strength;
  final ui.Color color;
}

class _Flake {
  _Flake(this.x, this.y, this.size, this.speed, this.phase, this.drift);
  double x;
  double y;
  final double size;
  final double speed;
  double phase;
  final double drift;
}

class _SnowField {
  final List<_Flake> _flakes = [];
  final math.Random _r = math.Random();

  _Flake _spawn(Vector2 canvas, {bool anywhere = false}) {
    final size = 1.5 + _r.nextDouble() * 4.0; // bigger = closer = faster
    return _Flake(
      _r.nextDouble() * canvas.x,
      anywhere ? _r.nextDouble() * canvas.y : -6,
      size,
      25 + size * 18,
      _r.nextDouble() * math.pi * 2,
      0.6 + _r.nextDouble(),
    );
  }

  void update(double dt, Vector2 canvas, double amount, double wind) {
    final target = (amount * 260 * (canvas.x * canvas.y) / (1280 * 720))
        .round()
        .clamp(0, 600);
    var guard = 0;
    while (_flakes.length < target && guard++ < 6) {
      _flakes.add(_spawn(canvas, anywhere: true));
    }
    guard = 0;
    while (_flakes.length > target && guard++ < 3) {
      _flakes.removeLast();
    }
    for (final f in _flakes) {
      f.phase += dt * f.drift;
      f.y += f.speed * dt;
      f.x += (math.sin(f.phase) * 14 + wind * 45 * (0.5 + f.size / 4)) * dt;
      if (f.y > canvas.y + 6) {
        f.y = -6;
        f.x = _r.nextDouble() * canvas.x;
      }
      if (f.x > canvas.x + 6) f.x = -6;
      if (f.x < -6) f.x = canvas.x + 6;
    }
  }

  void render(ui.Canvas canvas, ui.Paint paint) {
    for (final f in _flakes) {
      paint.color = ui.Color.fromRGBO(
          255, 255, 255, (0.4 + f.size / 8).clamp(0.0, 0.95));
      final s = f.size.roundToDouble();
      canvas.drawRect(
          ui.Rect.fromLTWH(f.x.floorToDouble(), f.y.floorToDouble(), s, s),
          paint);
    }
  }
}