# Changelog

Notable changes to the SHOTOKAN REFramework mods, newest first. Every push adds its changes here.

## 2026-12-27 (capture_replay v4.4: the pause after a round above 60 drawn frames a second)
- capture_replay.lua v4.4 (T-227): `wait_pace` counts for 60 drawn frames a second and shrinks above that, so the pause keeps its length; `draw_rate` in `info.capture`. docs/capture-reference.md describes both.

## 2026-12-27 (capture_replay v4.3: more of a replay plays fast)
- capture_replay.lua v4.3 (T-227): `super_live`, `last_ko_tail` and `after_match` in `capture_mode.json`, all off by default. The game stays fast until a finishing super starts, in the last round's K.O. and on the way to the result menu once the capture is saved. In a test of three replays every shared battle frame matched the earlier captures.
- `capture_status.json` names the last saved capture (`saved`, `saved_at`).
- docs/capture-reference.md describes all of them.

## 2026-12-24 (README thanks)
- README: thanks to Satorha, Schmiddy, DoYouWannaTaste, Cheez and Exous for their feedback and help testing SHOTOKAN.
- README: one more thank-you, for technical support and resources.

## 2026-12-24 (capture_replay v4.2: faster round endings)
- capture_replay.lua v4.2 (T-207): `wait_pace` and `ko_tail` in `capture_mode.json` speed up the wait after a round and part of the round's end in battle-frame mode, about 4 seconds a round. Never after the last round or a round won by a super. Both are off by default; without them nothing changes. `batch_record.py --no-obs` in the tools repo sets them.
- docs/capture-reference.md describes both settings.

## 2026-12-23 (capture_replay v4.1: every projectile slot, fast reading mode, the match's gauges)
- capture_replay.lua logs every work slot the game has. Up to v3.9 only the first 16 were read, and the game doesn't use a slot twice within a round, so rounds with more objects than that lost the later ones. An object that is over is no longer read in full every frame, so projectile-heavy rounds cost less than before.
- Two reading modes, chosen in `reframework/data/capture_mode.json`: "regular" (the default, one read per drawn frame, use with OBS) and "battle_frame" (one read per battle frame, in replays only, with an optional fast-forward). `batch_record.py --no-obs` in the tools repo sets the mode and puts it back.
- Every capture carries `info.capture`: the script version, mode, fast-forward settings, frames read, the time reading took and the highest slot used.
- `info.round_results` holds both super gauges at the end of each round of the real match (`sa_gauge_start`), read when the match starts. A replay sometimes plays another fight than the match after many replays in one game session; `batch_record.py` in the tools repo compares the two and sets such a capture aside.
- docs/capture-reference.md: the two reading modes, `info.capture`, slots past 16, the `fight_st` values, super art and Critical Art in `finish_type`.

## 2026-12-22 (batch_replays: dead replay-ID box)
- batch_replays.lua: after "No such replays found", SF6 reopens the replay-ID box with its `ResultEvent` cleared, so the next submitted ID went nowhere and sat in "searching" until the 90 s timeout. The mod now checks the box's `ResultEvent` before submitting; when it is nil it closes the box (Escape) and reopens it from Keyword Search (F alone, the cursor is still on "Search by Replay ID"), which gives a box with a live handler. New config sequences `close_box` and `reopen_box`; the normal path is unchanged. Found and tested live on the second recording PC.

## 2026-12-13 (capture_replay v3.7)
- capture_replay.lua v3.7: `projectile_pos` logs each live work slot's position every frame (`[frame, slot, x, y, vx]`, from the slot's `pos` / `speed`, the players' posX scale). Untested in game when pushed: check the first v3.7 captures for rows.
- Less work per frame: a work slot that is empty (`mActionId` -1) and was empty the frame before is skipped without reading its fields, and each type's field names are looked up once and cached. The projectile option is no longer marked experimental.
- docs/capture-reference.md: the projectile log's fields as read from 3,611 objects (the owner's move in `mMasterActId`, `routine_0` lifecycle, `attack_cnt` contact, `hit_st` contact codes, likely), the new `projectile_pos`, version notes.

## 2026-12-12 (name scrub)
- Replaced the player's real name with "shog" everywhere in the repo (comments, docs, changelog).

## 2026-12-10 (batch_replays.lua: Play Again recovery)
- After a replay, a dropped "down" key on the Play Again / End Replay menu confirmed Play Again and restarted the replay; the run then failed every later ID (87 of 229 on 2026-12-09). Now: a restarted replay is detected, played out and End Replay picked again (error after 3 restarts); a new job first closes any replay or end menu left open; longer waits around the menu keys.
- Also carries the playback-speed test from 2026-12-02 (`speed` in command.json, default 1: no change unless a job sets it).

## 2026-12-09 (capture reference)
- New `docs/capture-reference.md`: a technical reference for `capture_replay.lua`: when it records, every game object it reads, and each field in the saved file with its source, units and meaning (input bitmask with the screen-direction and button bits checked against real captures, positions in squares, gauges, hit data, battle stats, charge, projectiles, move names), version notes and known gaps.
- README links it.

## 2026-12-05 (box_probe v2)
- New `autorun/box_probe.lua`: a training-mode probe that logs every collision box (hitbox, hurtbox, invulnerable hurtbox, throw box, throw hurtbox, pushbox, clash and proximity boxes) for both players once per character, action ID and action frame, and saves `reframework/data/box_probe_<char id>_<time>.json`. `tools/box_library.py` in the tools repo turns the files into box libraries for the whiff-punish step. Field paths and box classification follow the community box viewer SheldonsBoxes.lua (SF6_Tools).
- v2 reads the character every frame and keys frames by it, so switching characters without pressing Clear no longer files one character's moves under another.

## 2026-12-04 (capture_replay v3.6)
- capture_replay.lua v3.6: each hit records `victim_counter` (the victim's `counter_dm_flag` = counter hit, `counter_fw_flag` = punish counter, `counter_trg`), set on the first hit of a combo, and `victim_hit` (from the victim's pDmgHitDT: FocusTgt, the Drive drained, negative on punish counters and Drive Impact; FocusOwn, SuperTgt, SuperOwn, DmgType, DmgKind, DmgValue, HitStun, HitStopTarget, ComboAdd, JuggleAdd). The analyzer reads them instead of estimating.
- Also brings in `dizzy` (the player's piyo_now_flag, stunned) per frame, added locally on 2026-12-02.

## 2026-12-03
- README: Install step 0 links REFramework for SF6 on Nexus Mods (https://www.nexusmods.com/streetfighter6/mods/73).

## 2026-11-24 (later)
- README: the analyzer is now `tools/shared_core_analyze.py`.

## 2026-11-24
- Character names live in one place: `data/sf6_moves/char_names.json` now lists all 32 characters by ID, and `capture_replay.lua` and `export_moves.lua` read it instead of carrying their own copy of the list. Names are unchanged (`M Bison`, `E Honda`, `C.Viper`, ...), so existing captures and the database still match. Replay Capture shows a warning if the file is missing.
- Update note: copy the new `char_names.json` into `reframework\data\sf6_moves\` together with the scripts, or every character saves as `char_<id>`.

## 2026-11-22
- Moved to the shotokan-sf6 organization (was shogberg/SF6-SHOTOKAN-mods): link to shotokan-sf6/tools.
## 2026-11-21
- Replay Capture and Move Export now draw under REFramework's **Script Generated UI** (like Batch Replays) instead of their own windows.

## 2026-11-19
- capture_replay v3.4: unfinished replays are discarded.
- batch_replays: screen-driven navigation with one-frame key presses.
- Exported move names ship for the full roster.
- Added export_moves and batch_replays.
- capture_replay v3.3: saves each player's CFN ID, platform, MR and LP.
- capture_replay v3.2: reads the character names saved by Move Export.
- capture_replay v3.1: per-frame capture, hit data and battle stats.
- Initial release.
