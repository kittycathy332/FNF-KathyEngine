# Compatibility layer tests

Run from the repository root:

```powershell
pwsh -NoProfile -File tests/run_pure_tests.ps1
```

The runner copies the three engine-independent modules
(`CompatDetect.hx`, `CompatData.hx`, `BarMath.hx`) into a clean temporary class path
and compiles `TestCompatDetect.hx` with Haxe 4.3.7 `--interp`. This avoids the repository's
root `import.hx`, which would otherwise pull in Flixel/OpenFL without the full game
dependencies.

What is covered (47 assertions):

- `CompatData`-backed API evidence and version masks;
- chart-format evidence (`psych_v1`, upgraded `psych_v1_convert`, unknown/null);
- comment/string stripping and global-call extraction;
- `healthBar` FlxBar/Bar member evidence;
- all fixture mods: 0.6.3 function, 0.6.3 FlxBar member, 0.7.3 API, `.hx`, 1.0.4 API,
  legacy-only API, no evidence, contradiction, and comment-only evidence;
- chart/mod intersection and the native-1.0.4 resolution rule;
- the pure 0.6.3 FlxBar value/percent conversions.

The tests do not require assets or a full engine build. A full build still needs the
target's pinned haxelibs (flixel 5.9.0, flixel-addons 3.3.2, flixel-ui 2.6.5, away3d,
polymod, ...) and the asset tree.
