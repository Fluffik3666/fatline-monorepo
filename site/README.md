# fatline.tech

The website at [fatline.tech](https://fatline.tech): the home page, How it works, Run a network, Support and Privacy. Fatline runs it. Your own network doesn't need it, and serves its own web app.

- `pages/` has the text of each page but the home page, and `site.json` their colors and links.
- `public/` is what the site serves: plain files, with no analytics or cookies. The home page's one script plays its clips, whose files are in `m/`. `worker.js` only answers requests for part of a clip, which Safari makes. `.well-known/` ties the domain to the app for links and passkeys.

The pages in `public/` are built by tools that aren't in this repo, so suggest a change to the text in `pages/`, or open an issue about the home page.

If you run your own copy of the app, write your own privacy and support pages: these describe Fatline's.
