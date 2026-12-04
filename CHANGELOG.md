# Changelog

Money Tracker for Horizon Roleplay (SA-MP, MoonLoader). By Tay Forbes. MIT licensed, 100% open source.

## 1.4 - Mats & drugs tab

**New: Mats & drugs tab.** The tracker now follows your materials, pot and crack the same way it follows your money: every change, and why it happened.

- **What you have:** your current mats, pot and crack, taken from `/stats` (the `(Materials: N) - (Pot: N) - (Crack: N)` line). Type `/stats` once after loading in so it knows your starting amounts.
- **Today / This week / This month:** how much of each came in and went out.
- **Why it changed:** a table that adds up each reason:
    - **Used**: "You used N grams of pot/crack!"
    - **Given**: "You have given NAME N Crack."
    - **Received**: when someone gives you some.
    - **Storage**: taking from or putting into your house safe, trunk and so on. Storage moves are listed but not counted as in or out, since the stuff is still yours.
    - **Made guns**: "* Your_Name created a Gun from Materials" (the amount comes from your next `/stats`).
    - **Got mats**: "The factory gave you N materials for your delivery".
    - **Gift**: the payday random gift and the Diamond Donator gift.
    - **Bought / Sold / Crafted / Taken**: buying, selling, crafting and confiscations.
    - **Unknown**: when `/stats` shows a different amount than the logged lines add up to, the difference is logged as Unknown, with the lines you got just before it, so you can see what happened. The amounts always end up matching `/stats`.
    - **While off**: what changed while the tracker wasn't running (the first `/stats` after you load in).
- **Log:** every change, filtered by item and month. Click a row to see the full server line and change its reason.
- **New command:** `/money items` (or `/money mats`, `/money drugs`) opens the Mats & drugs tab.
- **New files** in `moonloader\config\moneytracker\`: `items-YYYY-MM.jsonl` (one line per change) and `items.json` (what you had at the last change).

Still the same rules: it only reads server lines and `/stats`, never sends anything to the server, and draws nothing over players.

## 1.3 - Auto updates

- Updates itself from this GitHub repo: once when you load in it reads `version.txt`, then downloads, checks and installs a newer version. The old file is kept in `config\moneytracker\backup\`.
- In the Settings tab you can make it only tell you (then `/moneyupdate` installs) or turn the check off.
