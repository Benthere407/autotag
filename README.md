# autotag

An Ashita v4 addon for CatsEye / VanaCore. Run past the NPCs and it gets your assault tags
and orders for you.

## What it does

When you pass within range (default 5 yalms):

| NPC | What you get |
|---|---|
| Rytaal | Imperial Army I.D. tag. After an assault he needs two talks (the report, then the new tag); autotag does both. |
| Sorrowful Sage | Nyzul Isle Assault orders, once you have an I.D. tag and no orders |
| Shajaf | ISNM order |
| Shasharoon | Second ISNM order, once you have Shajaf's (spends up to 17,000 Imperial Standing) |

Each NPC can be switched on or off in the addon's window.

## Install

1. Copy this folder to `addons/ashita/autotag`.
2. In game: `/addon load autotag`

Loading autotag also unloads `autoassault`, its old name.

## First time

Talk to each NPC by hand once and pick the options you want. autotag learns the menu choices
and replays them from then on. All your characters share them (`learned.lua`).

The included `learned.lua` already has choices for Rytaal's tag, Sorrowful Sage and Shajaf.
Rytaal's after-assault report and Shasharoon's menu need no first talk: autotag
just talks to them. To pick different options, use `/autotag clear` and talk to the NPC again.

## Commands

`/autotag` or `/atag`

| Command | What it does |
|---|---|
| `/autotag` | Open or close the window |
| `/autotag status` | Show settings and what has been learned, in chat |
| `/autotag on` / `off` | Turn automation on or off |
| `/autotag dist <yalms>` | Set the trigger range (up to 6) |
| `/autotag clear <rytaal\|report\|sage\|shajaf\|shash\|all>` | Forget learned menu choices |
| `/autotag keep` | Save the last manual recording even though no result was seen |
| `/autotag reset` | Clear lockouts, cooldowns, the out-of-tags stop and the ISNM daily stops |
| `/autotag unstick` | Close a stuck NPC menu |
| `/autotag debug` | Turn debug output on or off |
