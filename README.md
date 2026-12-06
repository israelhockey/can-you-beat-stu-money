# Can You Beat Stu Money?

A browser hockey shootout. You get 5 shots against Stu Money in net, then challenge other players to beat your score. Every player has an account (name + 4-digit PIN), a win–loss record and a spot on the leaderboard. Challenges can go to a player in the game or out to anyone as a WhatsApp link.

It runs on any phone browser, with nothing to download.

## How it's built

- `index.html`: the whole game (rink, lobby, accounts, challenges)
- `img/`: Stu's goalie sprites, rendered from the Stu 3D model
- `config.js`: the database connection (Supabase URL + public key)
- `supabase/schema.sql`: the database tables and functions

Hosting is GitHub Pages (free). Accounts and records live in a free Supabase database. With `config.js` left empty, the game runs in **demo mode**, which saves everything on one device only.

## Going live (one time)

1. **Database:** create a free project at [supabase.com](https://supabase.com). Open **SQL Editor → New query**, paste all of `supabase/schema.sql`, and press **Run**.
2. **Keys:** in Supabase open **Project Settings → API**. Copy the **Project URL** and the **anon public** key into `config.js`.
3. **Hosting:** in this repo open **Settings → Pages**, set **Source** to *Deploy from a branch* and pick `main` / root. The game will be live at `https://<owner>.github.io/<repo>/`. Put that address in `config.js` as `siteUrl`.

The anon key is meant to be public. The tables are locked, and the game can only reach them through the functions in `schema.sql`, which check each player's token or PIN. PINs are stored as bcrypt hashes, and 5 wrong PINs lock a name for 10 minutes.

## Ideas to build next

- Player profile pages with head-to-head records
- Weekly champion and season resets
- Tournaments and brackets
- Harder goalie levels, or different goalies
- Sudden-death shootouts for ties
