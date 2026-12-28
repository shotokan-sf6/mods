# Replay capture: technical reference

How `autorun/capture_replay.lua` (Replay Capture v4.3) records a Street Fighter 6 replay, which game objects each field comes from,
and what the values mean. Written 2026-12-09 from the script and from real captures, last updated 2026-12-23. Meanings marked *likely* are inferred from the
data, not from game documentation; *unclear* means not worked out yet.

## How it fits together
| Script | Job | Output |
|---|---|---|
| `capture_replay.lua` | Reads both players' state every frame while a replay plays; saves when the match ends | `reframework/data/<ReplayID>.json` |
| `export_moves.lua` | Exports each character's action id → animation name table, and the game's state enums (run once per character, in training mode) | `reframework/data/sf6_moves/<id>_<Name>.json`, `enums.json` |
| `batch_replays.lua` | Searches for and plays replays by ID, driven by `batch_record.py` (tools repo) through `sf6_batch/command.json` / `status.json` | (plays the replay; the capture script records it) |
| `box_probe.lua` | Training-mode hitbox / hurtbox probe | box libraries |
| `data/sf6_moves/char_names.json` | Character id → name (`{"9": "Cammy"}`), shared by the capture, the export and the analyzer | |

The capture script reads the battle state once per drawn frame (`re.on_frame`) or once per battle frame (see "Two ways of
reading"). It writes no capture data during the match;
at `fight_st` 7 (match over) it reads the replay header, attaches move names and dumps the whole table with `json.dump_file`.
The SHOTOKAN analyzer (`tools/shared_core_analyze.py`, tools repo) turns the file into hits, combos, presses and the rest; its
decoding rules are in the tools repo, `skills/shared-core-review/references/shared-core-capture-data.md`.

## Two ways of reading (v3.8 and newer)
`reframework/data/capture_mode.json` chooses, and `batch_record.py` (tools repo) writes it. The file layout is the same either way.

| `mode` | Read | Use |
|---|---|---|
| `regular` (the default, and without the file) | once per drawn frame, in `re.on_frame` | with OBS, and whenever a replay is watched by hand |
| `battle_frame` | once per battle frame, after `app.BattleFlow.UpdateFrameEnd()`; replays only | `batch_record.py --no-obs` |

- **Why battle frames:** the game can run several battle frames between two drawings, and a drawn-frame reading only sees the last.
  At normal speed that costs nothing during the fight (0 lost in 2,563 captures) and a few frames right after each K.O., not the same
  ones every time.
- **Fast-forward** (`fast_forward: true`, battle-frame mode only): after a battle frame the game asks
  `app.BattleRollback.UpdateLoopCondition()` whether to run another one before drawing. The script answers yes, up to
  `max_per_draw` (15) battle frames per drawn frame. A paused replay stays paused.
- **Where it stays at normal speed:** the last frames of a round (`end_margin` 45, or 20 with `short_tail`; `super_margin` 600 when the
  round ends on a super, or on a finish the replay doesn't tell) and everything from the K.O. to the next round. The round's length comes from the
  replay's own input data: `fight_st` 5 starts exactly there. `intro` and `round_call` also speed up those two parts.
  v4.2: `wait_pace` N plays the wait after a round (`fight_st` 6) at N battle frames per drawn frame, `ko_tail` 80 frames of the round's end
  (`fight_st` 5) fast; both off by default, never after the last round or a round won by a super. The wait is 301 battle frames at normal speed and 372 to 432 when it is played faster; nothing reads it.
  v4.4: `wait_pace` counts for 60 drawn frames a second. When the game draws more (over 66, measured four times a second), each drawn frame gets `wait_pace` * 60 / rate
  battle frames, never less than one, so the wait doesn't get longer.
  v4.3, all three off by default and switched one by one:
  - `super_live`: before a round that ends on a super the game stays fast until a super starts (a super gauge loses 9000 or more of the 10000 a bar
    has, in one battle frame), then plays at normal speed to the round's end. It looks at the last `super_margin` (600) frames for `finish_type` 6 and
    the last `ca_margin` (700) for 7, 0, 4 and 8. When a super started in the 700 frames before that, or a gauge can't be read, all of that stretch
    plays at normal speed.
  - `last_ko_tail`: the 80 frames of `ko_tail` after the last round too, not after a super.
  - `after_match`: fast from `fight_st` 7 to the result menu, at most 400 battle frames, and only once the capture is written.
- **`fight_st` moves on after `UpdateFrameEnd`,** as do the timer's restart and the intro poses, so the last battle frame before a
  drawing is read again when the game draws. That is the moment the regular mode reads.
- **`capture_status.json`** names the last capture that was saved by itself: `saved` (the replay ID) and `saved_at` (v4.3, both modes).
- **Safety:** `until` (a time, renewed while a run lasts) makes the file count as regular once it has passed; `token` comes back in
  `capture_status.json`, so the writer sees that its file was picked up. "Back to regular" in the menu wins over both.
  Fast-forward stops for the rest of a match after a read error, a missed frame or a round length that can't be read.
- In-game tests (2026-12-23, v3.9, 13 replays with all three switches): every field the same as in regular captures during the fight.

## When it records
- **Every frame of a match** (`fight_st` 1-6), drawn frames or battle frames. A frame is skipped when nothing in a key changed (round, stage timer, both players'
  action id and action frame, posX, input, HP), so pauses and hitstop freezes don't repeat. Frame numbers `i` count stored frames,
  not game frames.
- **Match over** (`fight_st` 7): saves once as `<ReplayID>.json` (or `replay_<time>.json` without an ID), then clears the buffer.
- **Out of a fight** (`fight_st` 0) for about 300 frames with unsaved data: the buffer is dropped ("discarded an unfinished
  replay"), so a replay left early doesn't get glued onto the next one.
- The REFramework menu (Script Generated UI > "Replay Capture v4.3") shows the reading mode, and can pause recording, clear the buffer, save manually and turn
  projectile recording off.

## Game objects read
All through REFramework's `sdk`. `gBattle` is a static type; its fields are read with `get_field(...):get_data(nil)`.

| Object | Used for |
|---|---|
| `gBattle.Game` | `fight_st` (battle phase), `stage_timer` |
| `gBattle.Round` | `RoundNo`, `play_timer` (the round clock) |
| `gBattle.Player.mcPlayer[0/1]` | Per-player state: life, Drive, stun timers, position, flags, damage info, counter flags |
| `gBattle.Player.mPlayerType[0/1].mValue` | Character ids (re-read every frame: on a match's first frame they can still be the previous match's) |
| `gBattle.Team.mcTeam[0/1]` | Super gauge, combo count and damage |
| `gBattle.Rollback:GetLatestEngine().ActEngines[0/1]._Parent._Engine` | Current action id and action frame (the rollback engine's latest state) |
| `gBattle.Input.StorageData.Info[0/1]` | Raw input bits, input side, control type |
| `gBattle.Stats.Info[0/1]` | Battle stats (parries, techs, Drive use...) |
| `gBattle.Command.StorageData.UserEngines[0/1].m_charge_infos` | Charge-input state |
| `gBattle.Work.Global_work` | Work slots: projectiles and other objects (every slot since v4.0, the first 16 before; positions from each slot's `pos` / `speed`, v3.7) |
| `app.BattleReplayDataManager._ReplayList._items[0]` | Replay header: ID, players, MR / LP, battle type, round results; battle-frame mode also reads `ReplayData.InputData` for each round's length |
| `app.BattleReplayDataManager.get_IsReplayFlow()` | Whether the battle is a replay (battle-frame mode is for replays only) |
| `nBattle.ACT_ST.ID` (enum) | Names for `act_st` |

## File layout
```
{ "info": {...}, "frames": [...], "hits": [...], "stats": [...], "charge": [...], "projectiles": [...], "projectile_pos": [...], "move_names": {"p1": {...}, "p2": {...}} }
```

### info (replay header, read at match end)
| Field | Source | Notes |
|---|---|---|
| `replay_id` | `item.ReplayID` | e.g. `W7JHNQXTB` |
| `p1_name`, `p2_name` | `ReplayInfo.player1_info.player.fighter_id` | CFN display name |
| `p1_cfn_id`, `p2_cfn_id` | `...player.short_id` | Buckler short id (string) |
| `p1_platform`, `p2_platform` | `...player.platform_name` | |
| `p1_mr`, `p2_mr` | `...player1_info.master_rating` | MR before the game; 0 / missing below Master |
| `p1_lp`, `p2_lp` | `...league_point` | League points; -1 = unranked. Captures before v3.3 have no LP |
| `battle_type` | `ReplayInfo.replay_battle_type` | 1 ranked, 2 casual, 3 Battle Hub, 4 custom room (same numbering as Buckler) |
| `p1_char_id`, `p1_char` (and p2) | `mPlayerType[n].mValue` + `char_names.json` | `char_<id>` when the id isn't named yet |
| `p1_control`, `p2_control` | `Input.StorageData.Info[n].CommandType` | 0 Classic, 1 Modern |
| `round_results` | `ReplayData.ReplayInfo.RoundInfo` | One entry per round slot (5): `round` (1-based), `win_player` (0 = P1, 1 = P2), `finish_type` (0 = round not played, 3 *likely* time over, 6 super art, 7 Critical Art; the others are *unclear*). `sa_gauge_start` (v4.1): both super gauges at the END of the round in the real match, P1 first (`RoundInfo.SAGaugeStart`, despite its name). Read when the match starts, because the game writes into `RoundInfo` during playback; missing outside replays. In a capture that shows the real match they equal both players' `super` from the round's first `fight_st` 5 frame on, where the gauges stay still until the next round. The analyzer reads winners from here |
| `round_info_changed` | the script | v4.1, only when it happened: the names of the round results (`win_player`, `finish_type`) that changed between the match's start and its end |
| `player_fields` | type definitions | Older captures only: a one-off list of field names on the player objects, kept for discovery |
| `note` | | Reminder that `input` is raw bits |
| `capture` | the script | v4.0: how the capture was made, in every capture (v3.8 and v3.9: battle-frame captures only). `version`, `mode` (`regular` / `battle_frame`), `fast_forward`, `frames`, `top_slot` (highest work slot used), `read_seconds`. Battle-frame captures add the switches (`max_per_draw`, `end_margin`, `super_margin`, `intro`, `round_call`, `short_tail`), `round_lengths` and counters: `battle_frames`, `drawn_frames`, `added_frames`, `missing_frames`, `read_errors`, `fast_stopped` (why fast-forward stopped), `hook_seconds` (time spent reading), `check` (the two readings of each drawn frame's last battle frame compared) v4.3 adds `super_live`, `ca_margin`, `last_ko_tail`, `after_match` and `slowed` (each round whose last stretch played at normal speed: `round`, 1-based, `stage_timer`, `why` = `super` or `gauge`). v4.4 adds `draw_rate` (drawn frames a second over the match) |

### frames (one per stored frame)
| Field | Source | Notes |
|---|---|---|
| `i` | | Stored-frame counter, from 1 |
| `round` | `Round.RoundNo` | **0-based** (round 1 is 0) |
| `round_timer` | `Round.play_timer` | The round clock the players see (99 down to 0); used for "@timer" references |
| `stage_timer` | `Game.stage_timer` | Frame counter for the battle |
| `fight_st` | `Game.fight_st` | 0 out of a fight, 1 before a round, 2 character intro (260 frames), 3 round call (190 frames), **4 live play**, 5 after the K.O., 6 the wait before the next round (301 frames), 7 match over. Analysis that needs live play (corner time, burnouts, punish windows) keeps `fight_st == 4` |
| `p1`, `p2` | | Player state, below |

### Player state (`frames[].p1` / `p2`)
| Field | Source | Meaning / units |
|---|---|---|
| `action_id` | engine `get_ActionID()` | Current action (animation); name it with `move_names` (`"%04d"` keys) |
| `action_frame` | `get_ActionFrame()` (sfix) | Frame within the current action |
| `end_frame` | `get_ActionFrameNum()` | The action's total length |
| `margin_frame` | `get_MarginFrame()` | *unclear* (likely the action's cancel / recovery margin) |
| `hp` | `vital_new` | Life (10,000 for most characters) |
| `hp_recoverable_cap` | `heal_new` | Top of the white (recoverable) life; permanent damage = drop in this cap |
| `hp_cooldown` | `healing_wait` | *likely* frames before white life starts regenerating |
| `drive` | `focus_new` | Drive gauge, 10,000 a bar (60,000 = 6 bars) |
| `drive_cooldown` | `focus_wait` | *likely* frames before Drive regenerates |
| `burnout` | `incapacitated` | Burnt out |
| `super` | `mcTeam.mSuperGauge` | Super gauge, 10,000 a bar |
| `combo_count`, `combo_damage` | `mcTeam.mComboCount` / `mComboDamage` | This player's current combo, as attacker |
| `dir` | `BitValue` bit 128 | Facing: 1 = facing right (checked on walking frames, 2026-12-09) |
| `hitstop` | `hit_stop` | Hitstop frames left |
| `hitstun` | `damage_time` | Hitstun frames left |
| `blockstun` | `guard_time` | Blockstun frames left |
| `stance` | `pose_st` | Pose state (*likely* standing / crouching / air) |
| `act_st`, `act_st_name` | `act_st` + `nBattle.ACT_ST.ID` | Action state: FOOTWORK, WALK, DASH, JUMP, JUMP_NORM, JUMP_LAND, SIT, SITD, ATCK, SPECIAL, DEF, PARRY, CATCH, HOLD, DAMAGE, GETUP, UKEMI, SLEEP... |
| `throw_invuln` | `catch_muteki` | Throw invulnerability frames |
| `full_invuln` | `muteki_time` | Strike invulnerability frames |
| `juggle` | `combo_dm_air` | Juggle state; -1 when not being juggled |
| `buff` | `style_timer` | Install / mode timer (level 2 installs, Jamie's drinks and the like; > 0 while one runs) |
| `dizzy` | `piyo_now_flag` | Stunned |
| `posX`, `posY` | `pos.x.v` / `pos.y.v` ÷ 6,553,600 | Position in capture units (fixed point). **2 units = 1 training-room square**. Walls at about ±7.65; posY > 0 is airborne |
| `spdX`, `spdY` | `speed.*.v` ÷ 6,553,600 | Velocity (often 0 while walking: use the posX change between frames instead) |
| `pushback` | `vector_zuri.speed.v` ÷ 6,553,600 | Pushback speed |
| `input` | `Input...Info[n]._InputNew.u32` | Raw input bitmask, below |
| `input_side` | `InputSide` | 0 = player on the left |

### Input bits (`input`)
| Bit | Meaning | Bit | Meaning |
|---|---|---|---|
| `0x1` | Up | `0x10` | LP |
| `0x2` | Down | `0x20` | MP |
| `0x4` | Left (screen) | `0x40` | HP |
| `0x8` | Right (screen) | `0x80` | LK |
| | | `0x100` | MK |
| | | `0x200` | HK |

- Directions are **screen** directions: forward is `0x8` when `dir` is 1, else `0x4`. Diagonals combine (`0xa` = down-right).
- A button press is a bit that is set now and wasn't on the previous frame (`input & ~previous`).
- Checked 2026-12-09 on Classic controls: buttons against thousands of normals (5LP pressed with `0x10`, 2MK with `0x100`...),
  directions against about 6,000 walking frames. **Modern controls aren't verified.**
- Special strength: the game reuses one animation for several strengths (every Cammy Cannon Spike plays `SPA_CANNONSPIKE_H`), so
  the animation name can't be trusted for L / M / H. Read it from the last button pressed in the ~10 frames before the special
  starts (the analyzer does this since 2026-12-09). OD shows as two buttons, and as a 2-bar Drive drop.

### hits (one per hit event)
Recorded when a player's hitstun starts or the attacker's combo count goes up.

| Field | Source | Notes |
|---|---|---|
| `frame`, `round`, `stage_timer` | | `frame` is the stored-frame index `i` |
| `attacker`, `victim` | | `"p1"` / `"p2"` |
| `attacker_action_id`, `attacker_action_frame` | engine | The move that hit and how far into it |
| `attacker_combo_count`, `attacker_combo_damage` | `mcTeam` | 1 on a combo's first hit |
| `victim_action_id`, `victim_hp`, `victim_posY` | | What the victim was doing, life after the hit, airborne height |
| `victim_damage_info` | `mcPlayer[v].damage_info` (every numeric field) | `actID`, `dir`, `ext0`, `ext1`, `nageSE`, `pose`, `time` (reaction details; mostly *unclear*) |
| `victim_counter` | `counter_dm_flag`, `counter_fw_flag`, `counter_trg` | `dm` = counter hit, `fw` = punish counter (v3.6); set on a combo's first hit |
| `victim_hit` | `mcPlayer[v].pDmgHitDT` | The hit's data: `DmgValue` (damage), `HitStun`, `HitStopTarget`, `FocusTgt` / `FocusOwn` (Drive taken from the victim / given to the attacker; negative FocusTgt on punish counters and Drive Impact), `SuperTgt` / `SuperOwn` (super meter gained), `DmgType`, `DmgKind`, `ComboAdd`, `JuggleAdd` |

### stats (battle stats, only when something changes)
`{frame, round, stage_timer, player, changed: {field: value}}`: running totals from `Stats.Info[n]`, stored only for fields that
changed, so the frame of each change shows when it happened. Fields seen: `Parry`, `ParryJust` (perfect parries), `Throw`,
`ThrowTech`, `ThrowParry`, `DrvRev` (Drive Reversals), `DrvImp_Hit`, `DrvImp_HitDI`, `DrvImp_Punish`, `Gauge_DR`, `Gauge_RushC`
(Drive Rush cancel), `Gauge_RushP` (parry Drive Rush), `Gauge_DI`, `Gauge_DG`, `Gauge_EX`, `Gauge_Other` (Drive spent by kind),
`Super1`, `Super2`, `Super3`, `Super35` (supers used; Super35 *likely* Critical Art), `Stun`, `CornerTime`.

### charge (charge characters, only when it changes)
`{frame, player, charges: [{charge_frame, complete, keep_frame, start_index}, ...]}` from `m_charge_infos`: one entry per charge
direction the character has. Empty for characters without charge moves.

### projectiles (only when a slot changes)
`{frame, slot, fields}`: every numeric field of a `Global_work` slot, written when one of them changes. `slot` counts from 1.
- **Slots past 16 (v4.0).** The game hands slots out in order and doesn't use one twice within a round (400 captures, 5,167 objects), and up
  to v3.9 only slots 1-16 were read. So in older captures a round with more objects than that lacks the later ones; a slot 16
  in use is the sign. Slots 1-16 have a row on the first frame even when empty; higher ones only once they are used.
- An object that is gone (`routine_0` 3) keeps its slot, and its last values, until the round is over.

Read from 3,611
objects in 274 games (2026-12-13; bit meanings *likely*, not checked in training mode):
- `mActionId` -1 = an empty slot. `mMasterActId` is the owner's action id on the frame the object appears (every object checked):
  the move that threw it. One move name can cover several ids (Guile's `SPA_SONICBOOM` is 899-906, one per version).
- `pl_no` the owner (0 = p1), `pl_type` the owner's character id, `mActUniqueId` changes with each new object in a slot.
- `routine_0`: 1 flying, 2 contact, 3 gone. `attack_cnt` goes 0 -> 1 on the contact frame, where `hit_st` is set.
- `hit_st` on contact: `0x02000000` clash with another projectile; `0x00200000` parried, `0x00400000` perfect parried
  (checked against the battle stats, 2026-12-14); `0x00060000` absorbed by armor (Drive Impact, armored specials); `0x00040000` blocked; otherwise hit
  (`0x00800000` / `0x01000000` *likely* counter hit / punish counter).
- `BitValue` bit 128 is likely the object's facing, as for the players.
- The slots also hold objects that aren't fireballs: hit objects of moves (Luke's Flash Knuckle, A.K.I.'s Serpent Lash), placed
  objects (Blanka-chan dolls, JP's Departure portal) and super projectiles.
- No position: `pos` and `speed` are nested values the field dump skips (see `projectile_pos`).
- v3.7: a slot that is empty and was empty the frame before is skipped without reading its fields, and each type's field
  names are cached (both cut the per-frame work that could make a replay stutter). Untick the option in the menu if it still does.

### projectile_pos (v3.7, live slots every frame)
`[frame, slot, x, y, vx]`: each live slot's `pos.x`, `pos.y` and `speed.x`, divided by 6553600 like the players' `posX` (units;
1 training-room square = 2 units). Read with the same paths as the players' position; written while `mActionId` isn't -1, so also
for an object that is gone, with its last position, until the round is over.

### move_names
`{"p1": {"0400": "BAS_STD_Loop", ...}, "p2": {...}}`, copied at save time from `sf6_moves/<id>_<Name>.json` (written by
`export_moves.lua`; the repo ships files for the whole roster). Name prefixes: `ATK_` normals (`ATK_8xx` jump normals), `SPA_`
specials, `SA1` / `SA2` / `SAA` supers, `CAA` Critical Art, `NGA` / `NGS` throws, `DPA` Drive Parry, `ATK_CTA_4` Drive Reversal,
`ATK_CTA_RUSH` / `ATK_CTA_DASH` Drive Rush, `ATK_CTA` Drive Impact, `BAS_` movement. `DRD_*` is a guard animation, not Drive Rush.

## Version notes
- v3.1: per-frame capture, hit data and battle stats; character ids re-read every frame (earlier captures can carry the previous
  match's characters).
- v3.2: character names from `char_names.json` (saved by Move Export).
- v3.3: CFN ID, platform, MR and LP in the header.
- v3.4: unfinished replays are discarded.
- v3.6: counter hit / punish counter flags (`victim_counter`), `victim_hit`, `dizzy`.
- v3.7: `projectile_pos` (each live work slot's position every frame); empty work slots skipped and field names cached.
- v3.8, v3.9 (test versions, never released): the battle-frame mode and fast-forward; v3.9 reads `fight_st` on the same frame as the
  regular mode.
- v4.0: every work slot instead of the first 16; both reading modes; `info.capture` in every capture.
- v4.1: the match's super gauges at the end of each round (`sa_gauge_start`), to tell a playback that drifted from the match.
- v4.3: `super_live`, `last_ko_tail` and `after_match`; `saved` and `saved_at` in `capture_status.json`.
- See CHANGELOG.md for the full history.

## Known gaps
- Modern-control inputs aren't decoded or verified.
- Most `finish_type` values, `margin_frame`, `stance` values and most of `victim_damage_info` aren't mapped yet.
- Regular captures hold drawn frames, and both modes drop unchanged ones, so count time with `stage_timer` or `round_timer`, not with `i`.
- Hitboxes and hurtboxes aren't in the capture; `box_probe.lua` measures them in training mode.
