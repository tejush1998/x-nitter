<p align="center"><img src="public/xtime/logo.svg" width="88" alt=""></p>

# X Zen

**Your X feed as a short list of topics. Then it ends.**

One scrape. One list. And you've caught up. No infinite scroll, no replies, no posting.
Self-hosted, free and open source (this repo is `x-nitter`, built on Nitter).

<p align="center">
  <img src="screenshots/x-zen.gif" alt="A doomscroll gets pulled into X Zen's list of topics, and the list ends" width="100%">
</p>

The best way to keep up with your feed is as a list of topics. It saves you from excessive context switching and keeps doomscrolling from taking over. It's about taking in information with a level head, and taking back your time without the fear of missing out.

<p align="center">
  <img src="screenshots/1.png" alt="Screenshot 1" width="49%">
  <img src="screenshots/2.png" alt="Screenshot 2" width="49%">
</p>

## What can I do and not do?

You can't post, reply, or scroll a regular chronological home timeline. If that
sounds hard, it is. But that's the point: nothing to
post, no replies to check, nothing pulling you back in every five minutes.

You can still like a tweet or follow someone. Those are one-sided: you act on
what you read, and nothing comes back to pull you in.
## What else can I do?

- **Tweet recommendations** — switch it on
  from the dashboard's **Settings** menu. While it is on, every tweet page gets a **Recommended** button
  in the sidebar; clicking it finds 4-5 tweets worth reading next (nothing
  runs until you click). The LLM reads the tweet and a sample of its replies,
  writes three X searches (the core topic, an angle the replies raise, and
  fresh takes), then picks the best results with a one-line reason each.
  The picks are optimized for similarity to the tweet you're reading, not
  for clicks.
- **Profile summaries**: the ✦ button next to a profile's follow button
  toggles a section above the bio summarizing the user's posts, quotes and
  replies from the last two weeks (up to 100, no plain retweets): a
  one-line overview, then one line per topic they post about with their
  stance on it. 
- **Live translation**: on profiles, tweet pages and search, non-English
  tweets, quoted tweets and the bio are translated to English in place, with
  a "Translated from Japanese · Show original" toggle under each.


## Setup

You need Docker, an X account, and an API key for an OpenAI-compatible LLM
API (the default config uses [OpenRouter](https://openrouter.ai/keys)).

1. **Copy two cookies from X.** Log in to x.com in your browser, open
   DevTools → Application (Firefox: Storage) → Cookies → `https://x.com`, and
   copy the values of `auth_token` and `ct0`. They last for months and give
   full access to your account, so keep `.env` private.
2. **Download x-nitter and fill in `.env`:**

   ```bash
   git clone https://github.com/tejush1998/x-nitter.git
   cd x-nitter
   cp .env.example .env   # AUTH_TOKEN, CT0 and LLM_API_KEY
   ```

3. **Start it:**

   ```bash
   docker compose up -d --build
   ```

4. Open `http://localhost:8080` and click **Scrape**. Nitter's own
   pages (profiles, tweets, search, RSS) are at `http://localhost:8080/`.

Settings are in `data/xtime.config.jsonc`, each explained in a comment; run
`docker compose restart` after editing. When a scrape fails with "Cookies are
expired or invalid", put fresh values in `.env` and run
`docker compose up -d --force-recreate`.

## FAQ

**Are my cookies safe?** `auth_token` and `ct0` stay in `.env` on your
machine and are only sent to x.com, the same way your browser sends them.
The only other service X Zen talks to is the LLM you configure. It gets tweet
text to sort and translate, never your cookies.

**Can my X account get banned?** Possibly, as with any Nitter setup:
automated use is against X's terms. I've been using this for months at this point. Yet to face any issue.

**What does it cost?** X Zen is free. The LLM calls are on your key: a
scrape sends the new tweets (about 60) to the LLM to name the topics and sort
the tweets, plus any translations. On a small, fast model that's a fraction
of a cent per scrape.

**Can I use a local model?** Any OpenAI-compatible server that supports JSON
mode should work, with no API key. Add a provider in
`data/xtime.config.jsonc` and set `"provider"` to it, for example:

```jsonc
"local": {
  "model": "qwen3:8b",
  // Docker: the host machine is host.docker.internal, not localhost
  "baseUrl": "http://host.docker.internal:11434/v1",
  "apiKeyEnv": ""
}
```

**Why not just use the Following tab?** It's still a feed: chronological,
mixed topics, and it never ends. X Zen reads your For You feed (the one that
knows what you're into), groups it by topic so you aren't jumping from
politics to AI to crypto, and stops when you've seen it all.

## Without Docker

For working on the code, or to run x-nitter as a single native binary. You
need [Nim](https://nim-lang.org/install.html) 2.2, Python 3.10+, Node.js
20.6+ (only for `make_sessions.mjs`) and libsass; on Debian/Ubuntu also
`libpcre3` and `libsqlite3-0`. With `.env` filled in as above, from the repo
root:

```bash
nimble install -y --depsOnly
nimble scss && nimble md      # the CSS and the About page
cp nitter.example.conf nitter.conf
cp xtime.config.example.jsonc xtime.config.jsonc
python3 -m venv .venv && .venv/bin/pip install twifork curl_cffi
node --env-file=.env make_sessions.mjs   # again whenever the cookies change
nim c -d:release -o:./xnitter src/nitter.nim && ./xnitter
```

On a Mac, `nimble scss` can't find Homebrew's libsass. Build the CSS generator
and run it directly instead:
`nim c -o:/tmp/gencss tools/gencss && DYLD_LIBRARY_PATH=/opt/homebrew/opt/libsass/lib /tmp/gencss`.

Based on [Nitter](https://github.com/zedeus/nitter) (AGPLv3).
