# Tests of the share page

Development only. Nothing in this folder ships with the app.

```sh
npm install
npx playwright install chromium webkit firefox
npm run test:unit      # the format, against ../share-vectors.json, and the loader (also part of scripts/test.sh)
npm run test:browser   # the page in Chromium, WebKit and Firefox, at desktop and iPhone size
npm run test:engine    # links that the app's own engine makes in a bucket on this Mac, in Chromium and WebKit
node support/store.mjs # prints links to look at the page by hand
```

`run/` is a part of the complete run and is started by it (`ROLL_E2E=1 scripts/e2e.sh`).

The first browser test runs `ShareWebFixtureTests` in Swift once, which writes about 230 MB of shares into `.shares`. It
runs again when the Swift format changes. The page itself always comes from `Sources/RollShare/Resources`.
