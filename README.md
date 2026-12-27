# Guild Check

Tracks what your guild rolls on, who wins it, and everyone's average score. Built to run alongside
[Gargul](https://www.curseforge.com/wow/addons/gargul) master loot roll-offs. Plain `/roll`s for fun get their own separate tab.

## Install
**[Get it on CurseForge](https://www.curseforge.com/projects/1906910)** - the easiest way, and the CurseForge app keeps it up to date.

Or install it by hand:
1. On this GitHub page, click the green **Code** button, then **Download ZIP**.
2. Unzip it and open the `GuildCheck-main` folder. Inside is a folder called `GuildCheck`.
3. Move that inner `GuildCheck` folder into the `Interface/AddOns/` folder of your WoW Forever install
   (next to the game's `Wow.exe`, e.g. `World of Warcraft/_forever_/Interface/AddOns/`).
   You should end up with `.../Interface/AddOns/GuildCheck/GuildCheck.toc`.
4. Restart WoW, or type `/reload` if you're already in game.

Built for Interface 16001 (Forever 1.60.1). If it shows as out of date after a patch, tick "Load out of date AddOns".
Everyone in the guild who wants to contribute should install it.

## Use
`/gc` (or `/guildcheck`) opens the window, which has four tabs. The first three only use Gargul roll-offs:
- **Leaderboard** - average score, rolls, items rolled on, items won, best and worst. Click a header to sort
  (click **Won** for who wins the most items). Click a player to see everything they rolled on.
- **Items** - every item rolled off, how many rolled, the top roll and who won it. Click an item to see who rolled what.
- **Rolls** - every roll, newest first, with its item and type (MS, OS, ...).

- **Fun rolls** - scores for every `/roll` made outside a Gargul roll-off, kept apart from the rest.
  **Show rolls** lists them one by one.

The top-right button switches the time period.

Other commands:
- `/gc items` - open the Items tab
- `/gc fun` - open the Fun rolls tab
- `/gc announce` - post the top 5 to raid/party/guild chat (`/gc announce wins`, `score` or `fun` to choose)
- `/gc sync` - ask guildmates for the rolls they have
- `/gc min 5` - hide players with fewer than 5 rolls
- `/gc alerts` - toggle the winner message after your group does a fun roll-off
- `/gc import` - fill in missed rolls and winners from your own Gargul award history, last 2 days (`/gc import 7` for a week)
- `/gc guildonly` - toggle recording fun rolls from people outside the guild
- `/gc reset` - wipe all data

## How item tracking works
- While Gargul runs a roll-off, every `/roll` is saved with that item. When the item is awarded in Gargul, that
  player's roll is marked as won. Undoing or changing the award in Gargul updates it.
- It doesn't matter who runs the roll-off, and you don't need Gargul yourself. If your own Gargul doesn't report the
  roll-off, the item and winner are read from the loot master's `Gargul :` messages in party or raid chat.
  That needs Gargul's roll and award announcements turned on, which they are by default.
- `/gc status` shows whether roll-offs and awards are being picked up, how, and which rolls were skipped.
- **Average score** is on a 1-100 scale. Off-spec rolls (1-99) are stretched to the same scale so they count fairly.
- Roll-offs record everyone in the raid, guild or not. Only fun rolls can be limited to the guild.
- Winners come from Gargul's award, its chat announcement, or the loot message when someone loots an item they just rolled on.
- If someone gets an item without a recorded roll, it still counts as won and shows as "no roll". It never affects the average.
- Rolls recorded by versions without item tracking have no item attached, so they show under Fun rolls.

## How sharing works
WoW only shows a `/roll` to people nearby or in your group. Each copy of the addon records the rolls it sees
and sends them to the guild over a hidden addon channel, so everyone running it ends up with the same list.
When you log in, it asks the guild for rolls you missed while offline.
