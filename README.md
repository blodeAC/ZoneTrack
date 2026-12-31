# ZoneTrack

A quest tracker helper for WoW Forever. It keeps the default quest tracker showing the quests that matter where you are, sorts them by distance and points the quest arrow at the nearest one. No quest database: everything comes from what the game itself shows on your map.

## Install

With [instawow](https://github.com/layday/instawow):

```
instawow install github:blodeAC/ZoneTrack
```

or copy this folder to `World of Warcraft/_forever_/Interface/AddOns/ZoneTrack`.

## What it does

- Tracks every quest that has a highlighted area on your current zone's map, and untracks the rest. A quest whose area shows on the edge of this zone's map (a neighbouring zone, a dungeon entrance) counts too: if it's on the map, it's tracked.
- A quest you just accepted stays tracked until you reach the zone where its area is, so a "go to Ironforge" step stays visible all the way there. After that it is handled like any other quest; untracking it yourself ends this early.
- Inside a dungeon (which has no map of its own), tracks the quests filed under that dungeon's name in your quest log.
- Tracks finished quests waiting to be turned in, below this zone's quests. Hand-off steps (no item or spell reward, nothing to do but talk to someone) are skipped.
- Sorts the tracker nearest-first and points the quest arrow at the nearest quest. Standing inside a quest's highlighted area counts as distance 0, so that quest wins. Outside, distance is the game's own distance to the middle of the quest's nearest area.
- The tracker is sorted when you stop moving, when a different quest becomes the nearest, and when you change zones or accept or turn in a quest, so it holds still while you run. Reordering re-tracks only the quests that have to move up.
- While you move, the only check is whether a different quest has become the nearest, timed for the earliest moment that could happen (half the distance gap to the runner-up, at your current speed). Nothing runs while you stand still, stand inside an area, fly or fight; it catches up afterwards.
- Quests you track yourself stay tracked in every zone. Untracking one of this zone's quests by hand leaves it untracked until you change zones. A quest you point the arrow at yourself keeps it until it's turned in or you point the arrow somewhere else; clicking its map icon again hands the arrow back.
- A quest you just accepted gets the arrow and keeps it until it's turned in, so you finish with that quest giver first (a setting).
- Shows why: a short label next to a quest in the tracker when it isn't there just because its area is on this zone's map (pinned, new, turn-in), and on the arrow's quest when it doesn't have the arrow just for being the nearest (your pick, new quest, auto off). Hovering a quest's title in the tracker explains it in full, with its distance. Both are settings.

## Using it

- The spyglass button (starts at the top-left corner of the tracker): left-click sorts the tracker and points the arrow at the nearest quest now, right-click opens the settings, drag to move it.
- `/zonetrack` or Options > AddOns > ZoneTrack opens the settings.

## Settings

- Enabled
- Which quests are tracked: keep quests I track by hand; track finished quests where you turn them in; track finished quests from every zone (and skip hand-off quests); when there are more quests than the tracker holds, track first by quest log order or nearest
- Order and arrow: sort the tracker nearest-first; point the quest arrow at the nearest quest (and give it to a quest you just accepted)
- Showing why: label quests in the tracker; explain quests when you hover them
- Other: the game's own auto-tracking setting; show the ZoneTrack button; debug messages in chat

## First run

The first time it runs, ZoneTrack untracks every quest that has no area on your current zone's map, including ones you tracked by hand before installing it. Track those again and they stay tracked everywhere.
