# fatline.tech

The website at [fatline.tech](https://fatline.tech): the home page, How it works, Run a network, Support and Privacy. Fatline runs it. Your own network doesn't need it, and serves its own web app.

- `pages/` has the text of each page, and `site.json` has the home page.
- `public/` is what the site serves: plain files, with no scripts, analytics or cookies. `ios/latest.json` is how the TestFlight app learns of a newer build, and `.well-known/` ties the domain to the app for links and passkeys.

The pages in `public/` are built from `pages/` by a tool that isn't in this repo, so suggest a change to the text in `pages/`.

If you run your own copy of the app, write your own privacy and support pages: these describe Fatline's.
