# GuildCheck

## 1.7.1
- Fixed wins being counted twice, mostly when the loot master has Gargul's chat announcements turned off. Everyone in the guild should update: older versions can still send the extra wins to others.
- Wins are no longer lost when the loot master logs out or reloads right after an award, or when an award is made while a boss fight blocks addon messages.
- Changing an award in Gargul now moves the win to the new winner, also after a /reload or when the new winner didn't roll.
- Two copies of an item given to the same player right after each other now count as two wins.
- Fixed players showing up on two lines when the game writes their name differently. Existing data is cleaned up when you log in.
- Rolls you missed while offline are no longer skipped for good when a new roll comes in right after login, or when nobody was online to send them.
- Rolls made after an item was awarded are no longer tied to that item.
- Players who won an item without rolling are no longer announced with a score of 0, and `/gc min` hides them too.
- Brackets like transmog 1-50 now count.
- The winner message after a fun roll-off ignores people who aren't in your group.
- Chinese Gargul announcements with a points price now name the right winner.

## 1.7.0
- Item roll-offs now track everyone in the raid, not just guild members.
- Winners are marked much more reliably, including people from outside the guild and items looted without Gargul's award button.
- Items won without a recorded roll now show up too, marked "no roll".
- New `/gc import` fills in missed rolls and winners from your Gargul award history.
- Fixed guildmates being skipped when the game writes their name differently.
- `/gc status` now shows the last award and any skipped rolls.

## 1.6.1
- Updates now come through CurseForge. No gameplay changes.

## 1.6.0
- Picks up Gargul roll-offs and winners from raid and party chat, no matter who starts them. You don't need Gargul yourself.
- New `/gc status` command shows whether roll-offs are being picked up.
