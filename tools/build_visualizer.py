"""Builds HeySelector/Visualizer/visualizer.html from the Spectrum Player prototype.

Keeps the prototype's rendering (Line, Traveler, Traveler 2, Ring) and drops its audio
player and UI. Apple Music audio can't be analysed, so the spectrum is generated, and
the app drives the page through window.HeySelector (setPlaying, setMode, setInset).

Usage: python3 -I tools/build_visualizer.py <prototype.html> <output.html>
"""
import sys

source_path, output_path = sys.argv[1], sys.argv[2]
lines = open(source_path, encoding="utf-8").read().split("\n")


script_start = next(i for i, l in enumerate(lines) if l.strip() == "<script>" and lines[i + 1].strip() == "(() => {")
script_end = next(i for i in range(script_start, len(lines)) if lines[i].strip() == "</script>")
script = lines[script_start + 1:script_end]


def find(text):
    for i, l in enumerate(script):
        if text in l:
            return i
    raise SystemExit(f"Couldn't find in script: {text}")


# 1. Drop the audio engine, playlist, transport, collapse, and drag-and-drop code.
audio_start = find("//  Audio") - 1
audio_end = find("function wake() {}")
script[audio_start:audio_end + 1] = """  // Driven by the app: no audio element. The spectrum below is generated and locked to the
  // song's tempo (BPM from the agent) and its real playback position (synced from the app).
  let vizPlaying = false, trackBpm = 118, trackEnergy = 0.7, trackDuration = 0;
  let clockTime = 0, clockAt = 0, lastBeat = -1;
  function songTime() { return clockTime + (vizPlaying ? (performance.now() - clockAt) / 1000 : 0); }""".split("\n")

# 2. Replace live FFT analysis with a tempo-locked generated spectrum.
analyse_start = find("function analyse(dt) {")
analyse_end = next(i for i in range(analyse_start, len(script)) if script[i] == "  }")
script[analyse_start:analyse_end + 1] = """  function analyse(dt) {
    sinceKick += dt;
    const t = performance.now() / 1000;
    if (!vizPlaying) {
      for (let i = 0; i < NPTS; i++) {
        const x = i / NPTS;
        const target = 0.04 + 0.03 * Math.sin(x * 9 + t * 1.2) * Math.sin(x * 3 - t * 0.5);
        level[i] += (target - level[i]) * 0.05;
      }
      kick *= Math.exp(-dt * 7);
      return;
    }
    const st = songTime();
    const beatPos = st * trackBpm / 60, beatIndex = Math.floor(beatPos), sub = beatPos - beatIndex;
    if (beatIndex > lastBeat) {
      // A hit on every beat, heavier on the downbeat of each 4/4 bar.
      if (lastBeat >= 0) { kick = Math.max(kick, (beatIndex % 4 === 0 ? 1 : 0.7) * (0.55 + 0.45 * trackEnergy)); sinceKick = 0; }
      lastBeat = beatIndex;
    }
    const hat = Math.max(0, 1 - Math.abs(sub - 0.5) * 7);          // off-beat shimmer in the highs
    const fadeIn = Math.min(1, st / 6);
    const fadeOut = trackDuration > 0 ? Math.max(0, Math.min(1, (trackDuration - st) / 8)) : 1;
    const intensity = (0.45 + 0.55 * trackEnergy) * (0.35 + 0.65 * fadeIn * fadeOut);
    const groove = t * trackBpm / 120;                               // texture drifts at the song's pace
    for (let i = 0; i < NPTS; i++) {
      const x = i / (NPTS - 1);
      const env = 0.5 * Math.pow(1 - x, 1.3) + 0.28 * Math.exp(-Math.pow((x - 0.42) / 0.17, 2)) + 0.1;
      const wobble = 0.5 + 0.5 * Math.sin(x * 11 + groove * 2.3) * Math.sin(x * 4.7 - groove * 1.1) + 0.18 * Math.sin(x * 31 + groove * 5.3);
      let v = intensity * env * (0.5 + 0.5 * wobble) + kick * 0.4 * (1 - x) * (1 - x) + hat * 0.16 * trackEnergy * x * x;
      v = Math.pow(Math.max(0, Math.min(1, v)), 1.2);
      level[i] = v > level[i] ? v : level[i] + (v - level[i]) * 0.3;
    }
    kick *= Math.exp(-dt * 9);
  }""".split("\n")

# 3. The 3D history only records rows while music plays.
i = find("const playing = !!(analyser && ctx.state === 'running' && mode);")
script[i] = "    const playing = vizPlaying;"

# 4. The mode menu lives in the app now.
script.pop(find("const viewBtn = document.getElementById('viewBtn');"))
i = find("preset = p; viewBtn.textContent = PRESETS[p].name;")
script[i] = script[i].replace(" viewBtn.textContent = PRESETS[p].name;", "")
menu_start = find("// mode menu")
menu_end = find("addEventListener('pointerdown', e => { if (!e.target.closest('#modeWrap'))")
del script[menu_start:menu_end + 1]
script.pop(find("uiTick();"))

# 5. The app's bridge.
i = find("  applyPreset(preset);")
script[i + 1:i + 1] = """
  const stage = document.getElementById('stage');
  window.HeySelector = {
    setPlaying(on) { this.setClock(songTime(), on); },
    // The current song's tempo, energy (0...1), and length in seconds.
    setTrack(bpm, energy, duration) {
      trackBpm = bpm >= 40 && bpm <= 250 ? bpm : 118;
      trackEnergy = Math.max(0, Math.min(1, energy));
      trackDuration = duration || 0;
      lastBeat = Math.floor(songTime() * trackBpm / 60);
    },
    // The player's real position; between syncs the page counts forward on its own.
    setClock(time, on) {
      const jumped = Math.abs(time - songTime()) > 1;
      clockTime = time; clockAt = performance.now(); vizPlaying = !!on;
      if (jumped) lastBeat = Math.floor(time * trackBpm / 60);       // no burst of hits after a seek
    },
    setMode(p) { p = ALIAS[p] || p; if (PRESETS[p] && p !== preset) applyPreset(p); return preset; },
    // Keep the visual centred in the space the player sheet leaves (bottom on iPhone, right on wide screens).
    setInset(bottom, right) {
      stage.style.transform = right > 0 ? `translateX(${-right / 2}px)` : (bottom > 0 ? `translateY(${-bottom / 2}px)` : '');
    },
  };""".split("\n")

html = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<title>HeySelector Visualizer</title>
<style>
  html, body { margin: 0; height: 100%; background: #000; overflow: hidden; color: #fff;
    font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; -webkit-user-select: none; }
  #stage { position: fixed; inset: 0; transition: transform .5s cubic-bezier(.2,.8,.2,1); }
  canvas { display: block; position: fixed; inset: 0; width: 100%; height: 100%; }
  #labels { position: fixed; left: 0; right: 0; height: 14px; pointer-events: none; z-index: 1;
    font-size: 10px; letter-spacing: .08em; color: rgba(255,255,255,.3); }
  #labels span { position: absolute; transform: translateX(-50%); }
  #labels .end { top: 16px; font-size: 9px; letter-spacing: .25em; color: rgba(255,255,255,.22); }
  #labels .end.l { transform: none; } #labels .end.r { transform: translateX(-100%); }
  #dbg, #err { display: none; }
</style>
</head>
<body>
<div id="stage">
<canvas id="c"></canvas>
<canvas id="gl" style="display:none"></canvas>
<div id="labels"></div>
</div>
<div id="err"></div>
<div id="dbg"></div>
<script>
(() => {
""" + "\n".join(script[1:]) + """
</script>
</body>
</html>
"""
open(output_path, "w", encoding="utf-8").write(html)
print(f"Wrote {output_path} ({len(html)} bytes)")
