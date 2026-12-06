# Sound Audit Report — *Santa Claus in Trouble HD* (macOS Recomp)

This document records the complete audit of **all 264 audio files** in `data_audio_win32.pak`, **all 401 element definitions** in `elements.txt`, **all 25 `.caf` animation files**, **all 41 `.dat` level files**, **all 66 FMOD-calling functions** in `SantaClausInTrouble.exe`, and **all 57 FMOD runtime stubs** in `runtime/fmod_coreaudio.mm`.

---

## 1. Bugs Found & Fixed

### 1.1 `Voice::Stop` (`0x005276D0`) Leaked `SoundResource::active_instances` Across Level Loads, Deaths & Respawns
- **Root cause**: Whenever a level starts, changes, or Santa dies/respawns, `SoundSetManager::StopAll` (`0x00402980`) calls `Voice::Stop` (`0x005276D0`) on every active `Voice`. Unlike `Voice::OnEnd` (`0x00527440`) and `Voice::~Voice` (`0x005278D0`), `Voice::Stop` clears `setCallback(NULL)` and calls `stop(ch)` **without decrementing** `SoundResource::active_instances` (`[soundRes + 0x38]`).
- **Impact**: Once `active_instances >= max_instances`, `SoundResource::Play` (`0x004D79A0`) permanently refuses to play that sound for the rest of the session:
  - `Player_Respawn` (`max = 2`) leaked `1/2` on boot and stopped playing permanently after the first level load.
  - Looping 3D ambient sounds (`Fire_01` max 30, `Jumper_Idle` max 30, `Gears_01` max 35, `Gears_Small_01` max 50) leaked every active instance on every death or level transition (levels `009`, `010`, `403`, and `404` contain up to 55–61 fire emitters).
  - `Player_Dying`, `Player_Hurt`, `Player_LevelComplete` (`max = 2`) and any NPC sound (`Goblin_Idle`, `Hedgehog_Idle`, `Penguin_Idle`, `Crow_Idle`, `Minitroll_Idle`, `Snowman_Jump`, `Shoot_01`) mid-playback during a death/respawn/level load permanently leaked an instance slot.
- **Fix**: Installed a guest function hook on `0x005276D0` (`hook_voice_stop` in `runtime/fmod_coreaudio.mm`) that safely decrements `[soundRes + 0x38]` whenever `voice->channel != 0` before running the original `Voice::Stop`.

### 1.2 Async Decode Race on 11 Large WAVs (`> 256 KB`)
- **Root cause**: `fmod_sys_createSound_impl` only decoded PCM WAVs inline if `size <= 256 KB`. Eleven active WAVs (`fire_01.wav`, `santa_respawn_01.wav`, `jumper_idle_01.wav`, `waypoint_01.wav`, `extralife_01..02.wav`, `game_over_01..02.wav`, `santa_level_complete_01..02.wav`, and `present_03.wav`) were offloaded to a background worker, creating a race when played immediately at startup.
- **Fix**: Removed the 256 KB size cap for non-stream uncompressed PCM WAVs. All **246** loaded WAVs decode synchronously inline (`~12 ms` total on Apple Silicon); only `FMOD_CREATESTREAM` (`playlist01.mp3`) streams on the background worker.

### 1.3 Stale `CALLBACK_END` Safety & Master `ChannelGroup::stop()`
- **Root cause**: `Sound2D::~Sound2D` (`0x004D6C40`) calls `stop(ch)` followed by `Sound::release(snd)` without clearing the callback, risking a stale `CALLBACK_END` invocation on a freed guest object during the next `Studio::System::update()`. In addition, `ChannelControl::stop()` on `master_group` only stopped channels attached directly to `master_group` rather than child groups (`music`, `001`, `2D`, etc.).
- **Fix**: Cleared `pending_end_cb` and `callback_va` in `fmod_snd_release` and `fmod_grp_release`, and updated `fmod_cc_stop` on `master_group` to stop channels across all groups.

### 1.4 FMOD 5 3D Rolloff & `ChannelGroup` Looping Parity
- **Fix**: Updated `compute_3d_spatial` so `FMOD_3D_INVERSEROLLOFF` clamps distance at `max_d` per FMOD 5 specification (while `FMOD_3D_LINEARROLLOFF`, used by all 3D `SoundSet` and `Footsteps` sounds, linearly attenuates to `0.0` at `max_d`), and updated `audio_queue_cb` to honor `ChannelGroup` loop flags (`FMOD_LOOP_NORMAL | FMOD_LOOP_BIDI`).

---

## 2. Complete Audio Asset Catalog (264 Files in `data_audio_win32.pak`)

At boot, the game creates **247** FMOD sounds (`246` WAVs decoded synchronously inline + `1` streamed MP3) with zero duplicates and zero load failures. The remaining **17** WAVs are unreferenced assets shipped in the original PAK.

### 2.1 Player 2D Sound Sets (10 sets, 23 WAVs)

| Sound Set | Files | Count | Vol | Max | Trigger Function & Situation | Status |
|---|---|---:|---:|---:|---|---|
| `Player_Dying` | `santa_dying_01..02.wav` | 2 | 1.00 | 2 | `sub_0040CC40` — Santa dies (enemy hit, fall, hazard) | Verified |
| `Player_Hurt` | `santa_hurt_01..02.wav` | 2 | 1.00 | 2 | `sub_0040CC40` — Santa takes damage / knocked back | Verified |
| `Player_Extralife` | `extralife_01..02.wav` | 2 | 1.00 | 2 | `sub_0040CC40`, `sub_00423E60` — Extra life collected / awarded | Verified |
| `Player_Jump` | `santa_jump_01..03.wav` | 3 | 1.00 | 3 | `sub_0040E690` — First jump | Verified |
| `Player_Jump_2nd` | `santa_jump_2nd_01..03.wav` | 3 | 0.92 | 3 | `sub_0040E690` — Double jump | Verified |
| `Player_Respawn` | `santa_respawn_01.wav` | 1 | 1.00 | 2 | `sub_0040C600`, `sub_0040CC40` — Level start / respawn | Fixed & Verified |
| `Player_LevelComplete` | `santa_level_complete_01..02.wav` | 2 | 1.00 | 2 | `sub_00407910`, `sub_00407C10` — Level completed | Verified |
| `Player_GameOver` | `game_over_01..02.wav` | 2 | 1.00 | 2 | `sub_0040CC40` — Out of lives | Verified |
| `Player_Idle` | `santa_idle_01..05.wav` | 5 | 0.80 | 2 | `sub_0040CC40` — Standing idle (`2.5 s` start delay, `6.2 s` cooldown) | Verified |
| `Player_Idle_Misc_A` | `santa_idle_misc_01.wav` | 1 | 0.50 | 2 | `sub_0040CA50` — `IDLE_MISC_A` anim event in `santa_claus_idle_loop_02.caf` | Verified |

### 2.2 Enemy & Projectile 3D Sound Sets (8 sets, 34 WAVs)

All 3D `SoundSet` entries use `FMOD_3D | FMOD_3D_LINEARROLLOFF` (`mode = 0x200011`), distance-culled at `SoundMaxDistance = 70.0` (from `global.txt`), with camera listener offset `(0.0, 3.0, -7.0)` (`~7.62` units from Santa).

| Sound Set | Files | Count | Vol | Max | Min–Max Dist | Entities & Triggers | Levels | Status |
|---|---|---:|---:|---:|---:|---|---|---|
| `Goblin_Idle` | `goblin_01..06.wav` | 6 | 0.90 | 20 | 3–15 | `Wintertroll*` (`Steady 7.0 s`); `Yeti*` throw wind-up (`Jump 0.1 s`) | 27 levels (`002–010`, `101–106`, `302`, `304`, `401–404`, `501–504`, `main_menu`, `victory`) | Verified |
| `Hedgehog_Idle` | `hedgehog_01..10.wav` | 10 | 0.90 | 15 | 6–25 | `Hedgehog` (`Steady 8.5 s`) | `201–204` | Verified |
| `Penguin_Idle` | `penguin_01..08.wav` | 8 | 1.00 | 15 | 6–25 | `Penguin`, `Penguin_Walk_Only` (`Steady 6.5 s`) | `203–204`, `301–304`, `501–504`, `main_menu` | Verified |
| `Crow_Idle` | `crow_01..03.wav` | 3 | 1.00 | 20 | 10–30 | `Raven_Waypoint`, `Raven_Elevator`, `Raven_Auto`, `Raven_Sit` (`Steady 10.5 s`) | 22 levels (`006–011`, `102`, `106`, `111`, `202–204`, `301–304`, `401–404`, `501–504`, `main_menu`) | Verified |
| `Minitroll_Idle` | `minitroll_01..04.wav` | 4 | 0.70 | 10 | 5–20 | `Yeti_Little` (`Steady 7.0 s`) | `301–304`, `main_menu` | Verified |
| `Snowman_Jump` | `snowman_jump_01.wav` | 1 | 0.70 | 10 | 6–22 | `Snowman_Quick`, `Snowman_Turbo`, `Snowman_Elevator`, `Snowman_Auto` (`Jump 0.0 s`) | 15 levels (`005–007`, `009–010`, `104–106`, `202–203`, `302`, `304`, `401`, `403–404`, `502`) | Verified |
| `Shoot_01` | `shoot_01.wav` | 1 | 1.00 | 6 | 6–25 | `Yeti`, `Yeti_Short`, `Yeti_Rare`, `Yeti_Very_Long`, `Yeti_Friendly` (`Shoot 0.1 s`) | `302`, `304`, `501`, `victory` | Verified |
| `Carrot_Idle` | `carrot_01.wav` (16 kHz) | 1 | 0.60 | 5 | 6–22 | Commented out (`//Sound Steady "Carrot_Idle"`) in `elements.txt` — unused by original game | None | Loaded & Verified |

### 2.3 Level Element Sound Sets (7 sets, 8 WAVs)

| Sound Set | Files | Count | Mode | Vol | Max | Min–Max Dist | Entities & Triggers | Status |
|---|---|---:|---|---:|---:|---:|---|---|
| `Fire_01` | `fire_01.wav` | 1 | 3D Loop | 1.00 | 30 | 5–30 | `BuildWall_FirePlace`, `Torch`, `Campfire` (`Steady -1`, 25 levels) | Fixed & Verified |
| `Gears_Small_01` | `gears_01.wav` | *(shared)* | 3D Loop | 0.42 | 50 | 4–25 | `Cogwheel_Little_Vertical_Left/Right` (`Steady -1`, `504`, `main_menu`) | Fixed & Verified |
| `Gears_01` | `gears_01.wav` | 1 | 3D Loop | 0.50 | 35 | 5–32 | `Cogwheel_Vertical_Left/Right/_X` (`Steady -1`, `502–504`, `main_menu`) | Fixed & Verified |
| `Jumper_Idle` | `jumper_idle_01.wav` | 1 | 3D Loop | 0.40 | 30 | 5–18 | `Jumper_Small/Big/High_Small/Super_Small/Super_Big/Medium_Legacy` (`Steady -1`, 27 levels) | Fixed & Verified |
| `Jumper_Action` | `jumper_01.wav` | 1 | 2D | 0.80 | 3 | — | `sub_00439F30` — Santa bounces on any Jumper | Verified |
| `Present_Collected` | `present_01..03.wav` | 3 | 2D | 1.00 | 10 | — | `sub_0040CC40`, `sub_0042EA00` — Collecting `Collect_Present_A/B/C` (all 37 levels) | Verified |
| `Waypoint_Reached` | `waypoint_01.wav` | 1 | 2D | 0.90 | 2 | — | `sub_0040CC40` — Touching `Collect_Waypoint` (34 levels) | Verified |

### 2.4 Footsteps (`Footsteps ("Default", 3, 10, 1.0)` — 19 Categories, 177 Loaded WAVs)

Triggered by Santa walking (`STEP_LEFT` / `STEP_RIGHT` animation events in `santa_claus_walk_loop_01.caf` via `sub_0040CA50`, `0.25 s` cooldown) and landing (`sub_0040E9E0`, volume factor `1.9`).

| Ground Type | Prefix | Files | Vol | Physics Materials Mapped (`sound_sets.txt`) |
|---|---|---:|---:|---|
| `Dirt_Light` | `fs_dirt_light_` | 10 | 0.90 | `Standard` (default) |
| `Dirt_Medium` | `fs_dirt_medium_` | 10 | 1.00 | — |
| `Dirt_Heavy` | `fs_dirt_heavy_` | 10 | 1.00 | — |
| `Mud_Heavy` | `fs_mud_heavy_` | 10 | 0.04 | `Mushroom`, `MushroomIce` |
| `Grass_Light` | `fs_grass_light_` | 10 | 0.15 | `Grass` |
| `Grass_Medium` | `fs_grass_medium_` | 11 | 0.15 | — |
| `Grass_Heavy` | `fs_grass_heavy_` | 8 | 0.15 | — |
| `Marble_Light` | `fs_marble_light_` | 10 | 0.10 | `Pavement` |
| `Metal_Light` | `fs_metal_light_` | 10 | 0.30 | `Heavy`, `HeavyNoFriction`, `UltraHeavy`, `Iron` |
| `Snow_Light` | `fs_snow_light_` | 10 | 0.20 | `Snow` |
| `Ice_Medium` | `fs_ice_medium_` | 10 | 0.06 | `Ice`, `CapsuleSnow` |
| `Stone_Light` | `fs_stone_light_` | 10 | 1.00 | — |
| `Stone_Medium` | `fs_stone_medium_` | 8 | 1.00 | — |
| `Stone_Heavy` | `fs_stone_heavy_` | 10 | 1.00 | — |
| `Stone_Floor` | `fs_stone_floor_` | 10 | 0.30 | — |
| `Water` | `fs_water_` | 4 | 0.80 | — |
| `Wood_Medium` | `fs_wood_medium_` | 10 | 0.40 | `Wood`, `MoverLight`, `Swing`, `Ramp`, `Mover` |
| `Wood_Heavy` | `fs_wood_heavy_` | 6 | 0.10 | `Buffer`, `CapsuleWood` |
| `Wood_Floor` | `fs_wood_floor_` | 10 | 0.40 | — |

### 2.5 UI & Music (5 Files)

| Category | File | Format / Mode | Trigger / Reference | Status |
|---|---|---|---|---|
| UI | `click_01.wav` | 2D WAV | `interface.cui` — Menu button click | Verified |
| UI | `score_01.wav` | 2D WAV | `interface.cui` — Score tally tick | Verified |
| UI | `ui_focus_01.wav` | 2D WAV | `interface.cui` — Menu focus / highlight change | Verified |
| UI | `ui_error_01.wav` | 2D WAV | `interface.cui` — Invalid UI action | Verified |
| Music | `playlist01.mp3` | 2D Streamed Loop (15 min 18 s, 36.7 MB) | `sub_00406560` — Background music (`music` group) | Verified |

### 2.6 Unused Audio Files Shipped in `data_audio_win32.pak` (17 WAVs)

These files exist in the original Windows PAK, decode cleanly in our runtime, and are never loaded or referenced by the original executable or configuration files:

- `amb_loop_wind_01.wav` (1) — No references in `.exe`, `sound_sets.txt`, `elements.txt`, or level `.txt`/`.dat` files.
- `fx_torch_01.wav` (1) — Unreferenced; torches and campfires use `Fire_01` (`fire_01.wav`).
- `shoot_02.wav` (1) — Unreferenced; `Shoot_01` binds exact `"shoot_01"`.
- `wings_flap_01..04.wav` (4) — Unreferenced; Ravens only use `Crow_Idle` (`crow_01..03.wav`).
- `fs_water_heavy_01..10.wav` (10) — Unreferenced; `sound_sets.txt` only binds `"fs_water_"`, whose loader matches `fs_water_01..04.wav`.

---

## 3. Entities Intentionally Silent in Original Game Data

Scanning `elements.txt`, all 25 `.caf` animations, all 41 `.dat` levels, and the decompiled binary confirms that the following entities have **no sound configured in the original Windows game**:

- **Polar Bears** (`PolarBear`, `PolarBear_Quick`, `PolarBear_Turbo`, `PolarBear_Auto` — levels `301–303`, `401`, `501`, `502`): No `Sound` directives in `elements.txt` and no polar bear audio assets exist in `data_audio_win32.pak`.
- **Standing / Sliding Snowmen** (`Snowman_Standing`, `Snowman_Standing_Elevator` — levels `202`, `203`, `301`, `401`, `501`): Static/elevator snowmen (`Range 0`) with no `Sound` lines in `elements.txt`. Only hopping snowmen (`Snowman_Quick`, `Snowman_Turbo`, `Snowman_Elevator`, `Snowman_Auto`) have `Sound Jump "Snowman_Jump" 0.0`. (Note: `Element 5 "Snowman"` also lacks `Sound Jump`, but is never placed in any level.)
- **NPC Footsteps** (`Hedgehog`, `Wintertroll*`, `Penguin_Walk_Only`, `Yeti_Little`): Although `elements.txt` contains `Sound Footsteps "Default" 0.9`, none of the NPC `.caf` animations include `STEP_LEFT`/`STEP_RIGHT` animation events, and `Footsteps::Play` (`0x00436A00`) is only invoked by Santa (`0x0040CA50` / `0x0040E9E0`).
- **Mechanical Hazards & Obstacles** (`Trap_*`, `Hammer_*`, `Propeller_*`, `Swing_*`, `Capsule_*`, `Tree_*_Rotating`, `Ice_Prick_A/B`, `Pricks_*`): No `Sound` directives in `elements.txt`.

---

## 4. Verification Summary

- **Exhaustive C++ FMOD harness** (tested directly against `runtime/fmod_coreaudio.mm`):
  - **263 / 263 WAVs** decoded synchronously inline (`fail = 0`, `async = 0`, non-zero RMS PCM, immediate `Sound::getLength(MS) > 0`).
  - **`playlist01.mp3`** streamed cleanly (`est_len = 918302 ms`, non-zero PCM).
  - Verified 3D `FMOD_3D_LINEARROLLOFF`, `FMOD_3D_INVERSEROLLOFF` clamp, left-handed stereo panning, 50 consecutive `Voice::Stop` stop cycles with **0** leaked `active_instances`, `master_group->stop()`, and `Sound::release` stale-callback cancellation.
- **Signed standalone app build** (`Santa Claus in Trouble HD.app`): Built with `0` warnings and passed `codesign --verify --deep --strict`.
- **Live runtime check (`SCIT_DEBUG_AUDIO=1`)**: Confirmed `246/246` WAVs decoded inline (`zero_len = 0`), `playlist01.mp3` streaming on `g_stream_worker`, `Voice::Stop` hook actively preventing `active_instances` leaks on startup (`1 -> 0`), and live 3D NPCs (`Crow_Idle`, `Goblin_Idle`, `Penguin_Idle`, `Minitroll_Idle`), ambient loops (`Fire_01`, `Gears_01`, `Gears_Small_01`), player SFX, UI SFX, and `CALLBACK_END` callbacks all operating cleanly.
